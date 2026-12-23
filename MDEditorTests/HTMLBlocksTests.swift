import XCTest
@testable import MDEditor

/// HTML inside Markdown renders as an attachment while the paragraph keeps
/// its `rawBlock` source, so saving stays byte-for-byte.
@MainActor
final class HTMLBlocksTests: XCTestCase {
    private func storage(_ markdown: String) -> NSTextStorage {
        let storage = NSTextStorage()
        storage.setAttributedString(AttributedStringBuilder.build(MarkdownParser.parse(markdown)))
        StyleEngine.styleAll(storage)
        return storage
    }

    private func htmlBlockCount(_ storage: NSTextStorage) -> Int {
        var count = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if value is HTMLBlockAttachment { count += 1 }
        }
        return count
    }

    func testDetectsHTMLButNotDirectives() {
        XCTAssertTrue(HTMLBlocks.looksLikeHTML("<div align=\"center\">Hi</div>"))
        XCTAssertTrue(HTMLBlocks.looksLikeHTML("Line one<br>line two"))
        XCTAssertTrue(HTMLBlocks.looksLikeHTML("<!-- note -->"))
        XCTAssertFalse(HTMLBlocks.looksLikeHTML("@Directive { body }"))
        XCTAssertFalse(HTMLBlocks.looksLikeHTML("a < b and c > d"))
    }

    func testSanitizeStripsActiveAndRemoteContent() {
        let html = #"<p>Hi<script>alert(1)</script><img src="https://x.test/a.png" alt="Logo"><img src="local.png"><iframe src="https://x.test"></iframe></p>"#
        let clean = HTMLBlocks.sanitize(html)
        XCTAssertFalse(clean.contains("script"))
        XCTAssertFalse(clean.contains("https://"))
        XCTAssertFalse(clean.contains("iframe"))
        XCTAssertTrue(clean.contains("Logo"), "remote image becomes its alt text")
        XCTAssertTrue(clean.contains(#"<img src="local.png">"#), "local images stay")
    }

    func testRenderedBlockSavesOriginalSource() throws {
        let markdown = "# Title\n\n<div align=\"center\">\n  <b>Bold</b> and <i>italic</i>\n</div>\n\nAfter <kbd>⌘</kbd> key.\n"
        let text = storage(markdown)
        XCTAssertEqual(HTMLBlocks.renderAll(in: text, baseURL: nil), 2)
        StyleEngine.styleAll(text)
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value is HTMLBlockAttachment else { return }
            XCTAssertNil(text.attribute(.backgroundColor, at: range.location, effectiveRange: nil), "no code background behind rendered HTML")
        }
        XCTAssertEqual(htmlBlockCount(text), 2)
        XCTAssertEqual(MarkdownSerializer.serialize(text), markdown, "rendering never changes what's saved")
        // Rendered content is real text, with the bold kept.
        let block = try XCTUnwrap(HTMLBlocks.block(at: text.string.utf16.count > 0 ? (text.string as NSString).range(of: "\u{FFFC}").location : 0, in: text))
        XCTAssertTrue(block.attachment.rendered.string.contains("Bold and italic"))
        // Idempotent.
        XCTAssertEqual(HTMLBlocks.renderAll(in: text, baseURL: nil), 0)
    }

    func testCommentOnlyBlockStaysRaw() {
        let text = storage("Text\n\n<!-- hidden note -->\n")
        XCTAssertEqual(HTMLBlocks.renderAll(in: text, baseURL: nil), 0)
        XCTAssertEqual(htmlBlockCount(text), 0)
        XCTAssertTrue(text.string.contains("hidden note"))
    }

    func testEditingSourceUpdatesSaveAndRender() throws {
        let text = storage("Intro\n\n<p>Old</p>\n\nOutro\n")
        HTMLBlocks.renderAll(in: text, baseURL: nil)
        let location = (text.string as NSString).range(of: "\u{FFFC}").location
        let block = try XCTUnwrap(HTMLBlocks.block(at: location, in: text))
        HTMLBlocks.replaceSource("<p>New <b>text</b></p>", of: block.range, in: text, baseURL: nil)
        XCTAssertEqual(MarkdownSerializer.serialize(text), "Intro\n\n<p>New <b>text</b></p>\n\nOutro\n")
        let updated = try XCTUnwrap(HTMLBlocks.block(at: location, in: text))
        XCTAssertEqual(updated.attachment.rendered.string, "New text")
    }

    func testClearingSourceRemovesBlock() throws {
        let text = storage("Intro\n\n<p>Gone</p>\n\nOutro\n")
        HTMLBlocks.renderAll(in: text, baseURL: nil)
        let location = (text.string as NSString).range(of: "\u{FFFC}").location
        let block = try XCTUnwrap(HTMLBlocks.block(at: location, in: text))
        HTMLBlocks.replaceSource("  ", of: block.range, in: text, baseURL: nil)
        XCTAssertEqual(MarkdownSerializer.serialize(text), "Intro\n\nOutro\n")
    }

    func testRenderedTextFollowsAppearance() throws {
        let rendered = try XCTUnwrap(HTMLBlocks.render("<p>plain <a href=\"https://x.test\">link</a></p>", baseURL: nil))
        XCTAssertEqual(rendered.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .labelColor)
    }
}
