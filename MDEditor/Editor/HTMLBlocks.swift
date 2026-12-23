import AppKit

/// Rendered HTML inside Markdown.
///
/// The builder keeps HTML as a raw block: a paragraph whose `MDAttr.rawBlock`
/// holds the exact source (what the serializer writes back) and whose text
/// mirrors that source. After a load the editor swaps the mirrored text of
/// each HTML raw block for one `HTMLBlockAttachment` character that draws the
/// rendered HTML. The source of truth doesn't change: the paragraph still
/// carries `rawBlock`, so saving writes the original HTML byte-for-byte.
/// Editing goes through `replaceSource` (double-click → source popover).
@MainActor
enum HTMLBlocks {
    /// Raw blocks that are HTML (not directives / doxygen, which also
    /// become raw blocks): any tag or comment in the source.
    static func looksLikeHTML(_ source: String) -> Bool {
        source.range(of: #"<(/?[A-Za-z][A-Za-z0-9-]*(\s[^>]*)?/?|!--[\s\S]*?--)>"#, options: .regularExpression) != nil
    }

    /// Drops everything that would make the importer fetch from the network
    /// or run active content (it renders synchronously on the main thread):
    /// scripts, frames, embeds, external stylesheets, remote media. A
    /// remote image becomes its alt text.
    static func sanitize(_ html: String) -> String {
        var result = html
        let options: String.CompareOptions = [.regularExpression, .caseInsensitive]
        for tag in ["script", "style", "iframe", "object", "embed", "video", "audio", "noscript"] {
            result = result.replacingOccurrences(of: "<\(tag)\\b[\\s\\S]*?</\(tag)\\s*>", with: "", options: options)
        }
        result = result.replacingOccurrences(
            of: #"<(link|meta|base|source|track|iframe|embed|object|script)\b[^>]*>"#, with: "", options: options
        )
        // Remote images → their alt text (or nothing); local ones stay.
        guard let images = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: .caseInsensitive) else { return result }
        let matches = images.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let tag = String(result[range])
            let source = attribute("src", in: tag) ?? ""
            let isLocal = !source.isEmpty && !source.contains(":") && !source.hasPrefix("//")
            if !isLocal {
                result.replaceSubrange(range, with: escape(attribute("alt", in: tag) ?? ""))
            }
        }
        return result
    }

    /// The rendered HTML, styled like body text; nil when it renders to
    /// nothing visible (e.g. a lone comment), so the raw source stays.
    static func render(_ source: String, baseURL: URL?) -> NSAttributedString? {
        let font = StyleEngine.bodyFont
        let page = """
        <!doctype html><html><head><meta charset="utf-8"><style>
        body { font-family: -apple-system, "\(font.familyName ?? "Helvetica")"; font-size: \(font.pointSize)px; }
        img { max-width: 100%; }
        table { width: 100%; border-collapse: collapse; }
        th, td { border: 1px solid #c8c8c8; padding: 4px 8px; text-align: left; }
        </style></head><body>\(sanitize(source))</body></html>
        """
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.html,
            .characterEncoding: String.Encoding.utf8.rawValue,
        ]
        if let baseURL { options[.baseURL] = baseURL }
        guard let imported = try? NSMutableAttributedString(data: Data(page.utf8), options: options, documentAttributes: nil)
        else { return nil }
        // The importer ends every block with a newline.
        while imported.length > 0, CharacterSet.newlines.contains(imported.string.unicodeScalars.last!) {
            imported.deleteCharacters(in: NSRange(location: imported.length - 1, length: 1))
        }
        guard !imported.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || imported.containsAttachments(in: NSRange(location: 0, length: imported.length)) else { return nil }
        adaptColors(imported)
        return imported
    }

    /// The importer hard-codes black text; plain text follows the
    /// appearance (dark mode) instead. Explicit colors and links stay.
    private static func adaptColors(_ text: NSMutableAttributedString) {
        let whole = NSRange(location: 0, length: text.length)
        text.enumerateAttribute(.foregroundColor, in: whole) { value, range, _ in
            guard text.attribute(.link, at: range.location, effectiveRange: nil) == nil else { return }
            let color = (value as? NSColor)?.usingColorSpace(.sRGB)
            if color == nil || (color!.redComponent < 0.05 && color!.greenComponent < 0.05 && color!.blueComponent < 0.05) {
                text.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
            }
        }
    }

    // MARK: - Storage

    /// Swaps every HTML raw block's mirrored text for a rendered attachment.
    /// Returns how many blocks it rendered (callers restyle when > 0).
    @discardableResult
    static func renderAll(in storage: NSTextStorage, baseURL: URL?) -> Int {
        var targets: [(NSRange, String)] = []
        for paragraph in storage.mdParagraphRanges(in: NSRange(location: 0, length: storage.length)) {
            guard let source = storage.attribute(MDAttr.rawBlock, at: paragraph.location, effectiveRange: nil) as? String,
                  !(storage.attribute(.attachment, at: paragraph.location, effectiveRange: nil) is HTMLBlockAttachment),
                  looksLikeHTML(source) else { continue }
            targets.append((paragraph, source))
        }
        var count = 0
        // Back to front: earlier ranges stay valid.
        for (paragraph, source) in targets.reversed() {
            guard let rendered = render(source, baseURL: baseURL) else { continue }
            install(rendered, source: source, paragraph: paragraph, in: storage)
            count += 1
        }
        return count
    }

    /// The rendered block containing `index`, if any.
    static func block(at index: Int, in storage: NSTextStorage) -> (attachment: HTMLBlockAttachment, range: NSRange)? {
        guard index >= 0, index < storage.length else { return nil }
        var range = NSRange()
        guard let attachment = storage.attribute(.attachment, at: index, effectiveRange: &range) as? HTMLBlockAttachment
        else { return nil }
        return (attachment, range)
    }

    /// Replaces a rendered block's HTML. Empty source removes the block;
    /// source that no longer renders falls back to the raw text display.
    static func replaceSource(_ newSource: String, of range: NSRange, in storage: NSTextStorage, baseURL: URL?) {
        var source = newSource
        while source.hasSuffix("\n") { source.removeLast() }
        let paragraph = storage.mdParagraphRange(for: range)
        storage.beginEditing()
        defer { storage.endEditing() }
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            storage.deleteCharacters(in: paragraph)
            return
        }
        if let rendered = render(source, baseURL: baseURL) {
            install(rendered, source: source, paragraph: paragraph, in: storage)
        } else {
            var attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
            attributes.removeValue(forKey: .attachment)
            attributes[MDAttr.rawBlock] = source
            attributes[.font] = NSFont.monospacedSystemFont(ofSize: StyleEngine.bodyFont.pointSize, weight: .regular)
            let content = contentRange(of: paragraph, in: storage)
            storage.replaceCharacters(in: content, with: NSAttributedString(
                string: source.replacingOccurrences(of: "\n", with: "\u{2028}"), attributes: attributes
            ))
            storage.addAttribute(MDAttr.rawBlock, value: source, range: storage.mdParagraphRange(for: NSRange(location: paragraph.location, length: 0)))
        }
    }

    @discardableResult
    private static func install(_ rendered: NSAttributedString, source: String, paragraph: NSRange, in storage: NSTextStorage) -> NSRange {
        var attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
        attributes[.attachment] = HTMLBlockAttachment(source: source, rendered: rendered)
        attributes[MDAttr.rawBlock] = source
        let content = contentRange(of: paragraph, in: storage)
        storage.replaceCharacters(in: content, with: NSAttributedString(string: "\u{FFFC}", attributes: attributes))
        // Keep the terminating newline's paragraph attributes in step.
        let updated = storage.mdParagraphRange(for: NSRange(location: paragraph.location, length: 0))
        storage.addAttribute(MDAttr.rawBlock, value: source, range: updated)
        return updated
    }

    /// The paragraph minus its terminating newline.
    private static func contentRange(of paragraph: NSRange, in storage: NSTextStorage) -> NSRange {
        var length = paragraph.length
        if length > 0, (storage.string as NSString).character(at: NSMaxRange(paragraph) - 1) == 0x0A { length -= 1 }
        return NSRange(location: paragraph.location, length: length)
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        for group in 2...4 {
            if let range = Range(match.range(at: group), in: tag) { return String(tag[range]) }
        }
        return nil
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

/// One rendered HTML block: an attachment character whose cell draws the
/// rendered HTML across the text column.
final class HTMLBlockAttachment: NSTextAttachment {
    /// The HTML as written in the file.
    let source: String
    let rendered: NSAttributedString

    @MainActor
    init(source: String, rendered: NSAttributedString) {
        self.source = source
        self.rendered = rendered
        super.init(data: nil, ofType: nil)
        attachmentCell = HTMLBlockCell(rendered: rendered)
    }

    required init?(coder: NSCoder) { fatalError("not coded") }
}

/// Lays the rendered HTML out at the line fragment's width.
final class HTMLBlockCell: NSTextAttachmentCell {
    // Layout calls arrive on the main thread (TextKit 1 is main-only), but
    // the overridden methods are nonisolated.
    nonisolated(unsafe) private var rendered: NSAttributedString
    nonisolated(unsafe) private var cachedWidth: CGFloat = -1
    nonisolated(unsafe) private var cachedHeight: CGFloat = 0

    init(rendered: NSAttributedString) {
        self.rendered = rendered
        super.init(textCell: "")
    }

    required init(coder: NSCoder) { fatalError("not coded") }

    nonisolated private static let drawingOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]

    nonisolated func height(forWidth width: CGFloat) -> CGFloat {
        if abs(width - cachedWidth) > 0.5 {
            cachedWidth = width
            cachedHeight = ceil(rendered.boundingRect(
                with: NSSize(width: width, height: .greatestFiniteMagnitude), options: Self.drawingOptions
            ).height)
        }
        return max(cachedHeight, 1)
    }

    override func cellFrame(
        for textContainer: NSTextContainer,
        proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        let width = max(lineFrag.width - position.x - textContainer.lineFragmentPadding * 2, 40)
        return NSRect(x: 0, y: 0, width: width, height: height(forWidth: width))
    }

    override func cellSize() -> NSSize {
        NSSize(width: max(cachedWidth, 40), height: max(cachedHeight, 1))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        rendered.draw(with: cellFrame, options: Self.drawingOptions)
    }

    override func wantsToTrackMouse() -> Bool { false }
}
