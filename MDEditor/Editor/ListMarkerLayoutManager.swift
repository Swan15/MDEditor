import AppKit

/// List markers for the TextKit 1 stack.
///
/// `NSLayoutManager` never draws markers for `NSParagraphStyle.textLists`.
/// AppKit's own list UI puts the marker text into the string itself, which
/// this editor can't do: the attributed string is the source of truth and
/// the serializer reads list structure from `textLists` + `listItemStart`.
/// So the markers are purely visual: computed here and drawn in the
/// hanging indent (`StyleEngine` puts every line of an item at `headIndent`
/// and leaves the gutter to its left).
enum ListMarkers {
    /// Bullet glyph per bullet-list nesting level (cycles past the third).
    static let bullets = ["•", "◦", "▪"]

    /// Space between the marker and the item text.
    static let gap: CGFloat = 6

    /// The marker for the paragraph starting at `location`, or nil when it
    /// isn't the first paragraph of a list item (body text, or a
    /// continuation paragraph inside an item).
    static func marker(in text: NSAttributedString, at location: Int) -> String? {
        guard location < text.length else { return nil }
        let attributes = text.attributes(at: location, effectiveRange: nil)
        guard attributes[MDAttr.listItemStart] as? Bool == true,
              let lists = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists,
              let list = lists.last else { return nil }
        if let checked = attributes[MDAttr.checkbox] as? Bool {
            return checked ? "☑" : "☐"
        }
        if list.markerFormat == .decimal {
            return "\(ordinal(of: list, depth: lists.count, in: text, before: location))."
        }
        // Like browsers: only bullet-list nesting picks the glyph.
        let bulletDepth = lists.filter { $0.markerFormat != .decimal }.count
        return bullets[(bulletDepth - 1) % bullets.count]
    }

    /// 1-based position (offset by the list's start number) of the item at
    /// `location`: counts the earlier items of the same list object at the
    /// same depth, walking back until the list ends. Nested sub-items and
    /// continuation paragraphs in between are skipped, not counted.
    static func ordinal(of list: NSTextList, depth: Int, in text: NSAttributedString, before location: Int) -> Int {
        var count = 0
        var start = location
        let string = text.string as NSString
        while start > 0 {
            // Start of the previous paragraph.
            var previous = start - 1
            while previous > 0, string.character(at: previous - 1) != 0x0A { previous -= 1 }
            let attributes = text.attributes(at: previous, effectiveRange: nil)
            let lists = (attributes[.paragraphStyle] as? NSParagraphStyle)?.textLists ?? []
            guard lists.contains(where: { $0 === list }) else { break }
            if lists.count == depth, lists.last === list, attributes[MDAttr.listItemStart] as? Bool == true {
                count += 1
            }
            start = previous
        }
        return max(list.startingItemNumber, 0) + count
    }
}

/// The editor's layout manager: standard TextKit 1 layout plus list
/// markers drawn in each item's first line.
final class ListMarkerLayoutManager: NSLayoutManager {
    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0 else { return }
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        storage.enumerateMDParagraphs(in: characters) { paragraph in
            drawMarker(forParagraph: paragraph, storage: storage, origin: origin)
        }
    }

    private func drawMarker(forParagraph paragraph: NSRange, storage: NSTextStorage, origin: NSPoint) {
        guard let marker = ListMarkers.marker(in: storage, at: paragraph.location) else { return }
        if let checked = storage.attribute(MDAttr.checkbox, at: paragraph.location, effectiveRange: nil) as? Bool,
           let box = checkboxRect(forParagraphAt: paragraph.location) {
            drawCheckbox(checked: checked, in: box.offsetBy(dx: origin.x, dy: origin.y))
            return
        }
        let glyphIndex = glyphIndexForCharacter(at: paragraph.location)
        guard glyphIndex < numberOfGlyphs else { return }
        let attributes = storage.attributes(at: paragraph.location, effectiveRange: nil)
        let font = attributes[.font] as? NSFont ?? StyleEngine.bodyFont
        let style = attributes[.paragraphStyle] as? NSParagraphStyle
        var markerAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: (attributes[.foregroundColor] as? NSColor) ?? NSColor.labelColor,
        ]
        if marker.count == 1, ListMarkers.bullets.contains(marker) {
            markerAttributes[.foregroundColor] = NSColor.secondaryLabelColor
        }
        let text = NSAttributedString(string: marker, attributes: markerAttributes)
        let lineRect = lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        let baseline = location(forGlyphAt: glyphIndex).y
        let indent = style?.headIndent ?? 0
        let x = origin.x + lineRect.minX + indent - ListMarkers.gap - text.size().width
        let y = origin.y + lineRect.minY + baseline - font.ascender
        text.draw(at: NSPoint(x: x, y: y))
    }

    // MARK: - Task checkboxes

    /// The checkbox square of the task item whose first paragraph starts at
    /// `location`, in text-container coordinates; nil for anything else.
    /// Shared by drawing and click hit-testing so they always agree.
    func checkboxRect(forParagraphAt start: Int) -> NSRect? {
        guard let storage = textStorage, start < storage.length,
              storage.attribute(MDAttr.checkbox, at: start, effectiveRange: nil) is Bool,
              ListMarkers.marker(in: storage, at: start) != nil else { return nil }
        let glyphIndex = glyphIndexForCharacter(at: start)
        guard glyphIndex < numberOfGlyphs else { return nil }
        let attributes = storage.attributes(at: start, effectiveRange: nil)
        let font = attributes[.font] as? NSFont ?? StyleEngine.bodyFont
        let indent = (attributes[.paragraphStyle] as? NSParagraphStyle)?.headIndent ?? 0
        let lineRect = lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        let baseline = lineRect.minY + location(forGlyphAt: glyphIndex).y
        let side = (font.capHeight + 4).rounded()
        // Centered on the cap height, like the text's visual middle.
        let centerY = baseline - font.capHeight / 2
        return NSRect(
            x: lineRect.minX + indent - ListMarkers.gap - 2 - side,
            y: (centerY - side / 2).rounded(),
            width: side,
            height: side
        )
    }

    /// Rounded square; checked = accent fill with a white tick.
    private func drawCheckbox(checked: Bool, in rect: NSRect) {
        let radius = rect.width * 0.28
        if checked {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            let tick = NSBezierPath()
            let (x, y, w) = (rect.minX, rect.minY, rect.width)
            // Text views are flipped: y grows downward.
            tick.move(to: NSPoint(x: x + w * 0.26, y: y + w * 0.52))
            tick.line(to: NSPoint(x: x + w * 0.43, y: y + w * 0.69))
            tick.line(to: NSPoint(x: x + w * 0.75, y: y + w * 0.33))
            tick.lineWidth = max(1.5, w * 0.13)
            tick.lineCapStyle = .round
            tick.lineJoinStyle = .round
            NSColor.white.setStroke()
            tick.stroke()
        } else {
            let box = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
            box.lineWidth = 1.5
            NSColor.tertiaryLabelColor.setStroke()
            box.stroke()
        }
    }

    /// Item numbers depend on earlier paragraphs: after any edit, the rest
    /// of the document redraws so later markers renumber.
    override func processEditing(
        for textStorage: NSTextStorage,
        edited editMask: NSTextStorageEditActions,
        range newCharRange: NSRange,
        changeInLength delta: Int,
        invalidatedRange invalidatedCharRange: NSRange
    ) {
        super.processEditing(for: textStorage, edited: editMask, range: newCharRange, changeInLength: delta, invalidatedRange: invalidatedCharRange)
        let start = min(newCharRange.location, textStorage.length)
        let tail = NSRange(location: start, length: textStorage.length - start)
        if tail.length > 0 {
            invalidateDisplay(forCharacterRange: tail)
        }
    }
}
