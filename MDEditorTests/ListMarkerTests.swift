import XCTest
@testable import MDEditor

/// List markers are drawn by `ListMarkerLayoutManager` (TextKit 1 draws none
/// for `textLists`); the marker text itself is computed headlessly here.
@MainActor
final class ListMarkerTests: XCTestCase {
    private func storage(_ markdown: String) -> NSTextStorage {
        let storage = NSTextStorage()
        storage.setAttributedString(AttributedStringBuilder.build(MarkdownParser.parse(markdown)))
        StyleEngine.styleAll(storage)
        return storage
    }

    /// Marker of every paragraph, in order (nil for non-items).
    private func markers(_ markdown: String) -> [String?] {
        let text = storage(markdown)
        return text.mdParagraphRanges(in: NSRange(location: 0, length: text.length))
            .map { ListMarkers.marker(in: text, at: $0.location) }
    }

    func testBulletsByDepth() {
        XCTAssertEqual(markers("- a\n  - b\n    - c\n      - d\n- e"), ["•", "◦", "▪", "•", "•"])
    }

    func testOrderedNumbersCountItemsSkippingNestedOnes() {
        XCTAssertEqual(markers("1. a\n2. b\n   - x\n   - y\n3. c"), ["1.", "2.", "•", "•", "3."])
    }

    func testOrderedRespectsStartNumberAndNestedRestart() {
        XCTAssertEqual(markers("3. a\n4. b\n   1. s\n   2. t\n5. c"), ["3.", "4.", "1.", "2.", "5."])
    }

    func testSeparateListsNumberIndependently() {
        XCTAssertEqual(markers("1. a\n2. b\n\nText\n\n1. c"), ["1.", "2.", nil, "1."])
    }

    func testTaskItemsAndBodyText() {
        XCTAssertEqual(markers("Intro\n\n- [ ] todo\n- [x] done"), [nil, "☐", "☑"])
    }

    func testToggleCommandProducesMarkers() {
        let text = storage("one\n\ntwo")
        FormatCommands.toggleList(ordered: true, storage: text, selection: NSRange(location: 0, length: text.length))
        XCTAssertEqual(ListMarkers.marker(in: text, at: 0), "1.")
        XCTAssertEqual(ListMarkers.marker(in: text, at: 4), "2.")
        FormatCommands.toggleList(ordered: false, storage: text, selection: NSRange(location: 0, length: text.length))
        XCTAssertEqual(ListMarkers.marker(in: text, at: 0), "•")
    }

    func testToggleCheckboxFlipsAndSerializes() {
        let text = storage("- [ ] todo\n- [x] done")
        let second = text.mdParagraphRanges(in: NSRange(location: 0, length: text.length))[1].location
        XCTAssertTrue(FormatCommands.toggleCheckbox(at: 0, storage: text))
        XCTAssertTrue(FormatCommands.toggleCheckbox(at: second, storage: text))
        XCTAssertEqual(MarkdownSerializer.serialize(text), "- [x] todo\n- [ ] done\n")
        XCTAssertEqual(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .secondaryLabelColor)
    }

    func testToggleCheckboxIgnoresPlainText() {
        let text = storage("plain\n\n- bullet")
        XCTAssertFalse(FormatCommands.toggleCheckbox(at: 0, storage: text))
        XCTAssertFalse(FormatCommands.toggleCheckbox(at: text.length - 1, storage: text))
    }

    /// Clicking the drawn box hits the item; clicking the text doesn't.
    func testCheckboxHitTesting() throws {
        let text = storage("- [ ] todo")
        let layoutManager = ListMarkerLayoutManager()
        text.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 300, height: 1e6))
        layoutManager.addTextContainer(container)
        let view = MDTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40), textContainer: container)
        layoutManager.ensureLayout(for: container)
        let box = try XCTUnwrap(layoutManager.checkboxRect(forParagraphAt: 0))
        let origin = view.textContainerOrigin
        XCTAssertEqual(view.checkboxHit(at: NSPoint(x: box.midX + origin.x, y: box.midY + origin.y)), 0)
        XCTAssertNil(view.checkboxHit(at: NSPoint(x: box.maxX + 60 + origin.x, y: box.midY + origin.y)))
    }

    /// Items render with the marker in the gutter: text of every line at
    /// the indent, and a marker glyph actually drawn left of it.
    func testMarkerIsDrawnInGutter() throws {
        let text = storage("- item")
        let layoutManager = ListMarkerLayoutManager()
        text.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 300, height: 1e6))
        layoutManager.addTextContainer(container)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40), textContainer: container)
        view.backgroundColor = .white
        layoutManager.ensureLayout(for: container)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // Any non-white pixel left of the text indent = the marker.
        let gutterWidth = Int(StyleEngine.listIndent * rep.size.width.ratio(to: rep.pixelsWide))
        var inked = false
        for x in 0..<max(gutterWidth - 2, 1) {
            for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.brightnessComponent ?? 1) < 0.8 {
                inked = true
            }
        }
        XCTAssertTrue(inked, "expected a bullet drawn in the list gutter")
    }
}

private extension CGFloat {
    /// Pixels per point for a bitmap rep.
    func ratio(to pixels: Int) -> CGFloat { CGFloat(pixels) / self }
}
