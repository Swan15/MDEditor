import XCTest
import SwiftUI
@testable import MDEditor

/// Bug: switching documents left the new text far down the window until a
/// manual scroll. The text view's frame origin had drifted ≈400 pt down
/// inside the clip view (born from a zero-frame scroll view), so every
/// reset-to-top showed blank space. Runs the real SwiftUI window content.
final class ScrollHostingTests: XCTestCase {
    @MainActor
    func testSwitchingDocumentsShowsTopOfText() throws {
        let suite = "probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let long = (1...300).map { "Alpha paragraph \($0)" }.joined(separator: "\n\n")
        let fileA = dir.appendingPathComponent("a.md"); try long.write(to: fileA, atomically: true, encoding: .utf8)
        let fileB = dir.appendingPathComponent("b.md"); try "# Short\n\nJust a few lines.\n\n- one\n- two".write(to: fileB, atomically: true, encoding: .utf8)
        let fileC = dir.appendingPathComponent("c.md"); try (1...300).map { "Gamma \($0)" }.joined(separator: "\n\n").write(to: fileC, atomically: true, encoding: .utf8)
        let appState = AppState(userDefaults: defaults)
        appState.openDocument(at: fileA)
        let host = NSHostingView(rootView: ContentView().environment(appState))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.toolbar = NSToolbar()
        window.contentView = host
        window.orderFront(nil)
        func spin(_ t: Double = 0.5) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        spin(1)
        func find(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView, s.documentView is MDTextView { return s }
            for c in v.subviews { if let f = find(c) { return f } }
            return nil
        }
        let sv = try XCTUnwrap(find(host))
        func report(_ label: String) {
            let tv = sv.documentView!
            XCTAssertEqual(tv.frame.origin, .zero, "\(label): text view pinned to the clip view's top")
            XCTAssertEqual(sv.contentView.bounds.origin.y, -sv.contentInsets.top, accuracy: 1, "\(label): scrolled to the top")
        }
        report("A loaded")
        (sv.documentView as! NSTextView).scrollToEndOfDocument(nil); spin()
        appState.openDocument(at: fileB); spin(); report("B settled")
        appState.openDocument(at: fileC); spin(); report("C settled")
        (sv.documentView as! NSTextView).scrollToEndOfDocument(nil); spin()
        appState.openDocument(at: fileA); spin(); report("A again settled")
        window.orderOut(nil)
    }
}
