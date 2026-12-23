import XCTest
import SwiftUI
@testable import MDEditor

/// The connect sheet's browsing logic, over a local folder standing in for
/// the server.
@MainActor
final class RemoteFolderBrowserTests: XCTestCase {
    private func makeServer() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MDEditorBrowse-\(UUID().uuidString)", isDirectory: true)
        for path in ["notes/deep folder", "alpha", ".hidden"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: dir.appendingPathComponent("readme.md"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("skip.txt"))
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeBrowser(at path: String) throws -> RemoteFolderBrowser {
        RemoteFolderBrowser(
            recents: [try XCTUnwrap(RemoteLocation(host: "local", path: path))], hosts: ["local"],
            settings: AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "browse-\(UUID().uuidString)"))),
            makeRunner: { _ in LocalShellRunner() }
        )
    }

    func testBrowseSelectAndOpen() async throws {
        let browser = try makeBrowser(at: makeServer().path)
        XCTAssertNil(browser.target, "nothing to open before the first listing")
        await browser.goToAddress()
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(browser.entries.map(\.name), ["alpha", "notes", "readme.md"])
        XCTAssertEqual(browser.entries.map(\.isFolder), [true, true, false])
        let root = try XCTUnwrap(browser.location)
        XCTAssertEqual(browser.target, root, "no highlight: open the folder shown")

        browser.selection = "notes"
        XCTAssertEqual(browser.target?.path, root.path + "/notes")

        await browser.enter("notes")
        XCTAssertEqual(browser.entries.map(\.name), ["deep folder"])
        XCTAssertEqual(browser.address, root.displayName + "/notes")
        XCTAssertNil(browser.selection)
        await browser.enter("deep folder")
        XCTAssertEqual(browser.target?.folderName, "deep folder")
        XCTAssertTrue(browser.entries.isEmpty)

        await browser.goUp()
        await browser.goUp()
        XCTAssertEqual(browser.location, root)
        await browser.enter("readme.md")
        XCTAssertEqual(browser.location, root, "files can't be entered")
    }

    func testShowHiddenFiles() async throws {
        let browser = try makeBrowser(at: makeServer().path)
        await browser.goToAddress()
        XCTAssertFalse(browser.entries.contains { $0.name == ".hidden" })
        browser.settings.showHiddenFiles = true
        XCTAssertEqual(Set(browser.entries.map(\.name)), [".hidden", "alpha", "notes", "readme.md"], "no reload needed")
        browser.selection = ".hidden"
        XCTAssertEqual(browser.target?.folderName, ".hidden")
        browser.settings.showHiddenFiles = false
        XCTAssertEqual(browser.target, browser.location, "a hidden highlight must not be opened")
    }

    func testGoesUpFromHomeToRoot() async throws {
        let browser = try makeBrowser(at: "~")
        await browser.goToAddress()
        XCTAssertEqual(browser.location?.path, "~")
        await browser.goUp()
        XCTAssertEqual(browser.location?.path.hasPrefix("/"), true)
        let root = try XCTUnwrap(RemoteLocation(host: "local", path: "/"))
        await browser.go(to: root)
        XCTAssertNil(browser.parent)
        browser.selection = browser.entries.first?.name
        XCTAssertEqual(browser.target?.path, "/" + (browser.selection ?? "?"))
    }

    func testTypedLocations() async throws {
        let server = try makeServer()
        let browser = try makeBrowser(at: server.path)
        await browser.goToAddress()
        browser.address = "local:" + server.path + "/readme.md"
        XCTAssertNil(browser.target, "an unvisited address must not open the old folder")
        await browser.goToAddress()
        XCTAssertEqual(browser.selection, "readme.md")

        browser.address = "local:/not/here"
        await browser.goToAddress()
        XCTAssertEqual(browser.errorMessage?.contains("/not/here"), true)
        XCTAssertNil(browser.target)
        XCTAssertFalse(browser.isLoading)

        browser.address = "-oProxyCommand=x:~"
        await browser.goToAddress()
        XCTAssertEqual(browser.errorMessage?.contains("isn’t a valid"), true)
    }

    /// The sheet lays out with a populated list.
    func testSheetRenders() async throws {
        let browser = try makeBrowser(at: makeServer().path)
        await browser.goToAddress()
        browser.selection = "notes"
        let host = NSHostingView(rootView: RemoteConnectView(browser: browser, onOpen: { _ in }, onCancel: {}))
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(host.frame.size, NSSize(width: 540, height: 460))
        window.close()
    }
}
