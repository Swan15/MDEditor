import XCTest
@testable import MDEditor

/// SSH folders: location parsing, manifest parsing, sync planning, and an
/// end-to-end mirror round trip that runs the real remote scripts through
/// a local `sh` (standing in for the server).
@MainActor
final class RemoteWorkspaceTests: XCTestCase {
    // MARK: - RemoteLocation

    func testParsesHostAndPath() {
        XCTAssertEqual(RemoteLocation(parsing: "myserver:~/notes"), RemoteLocation(host: "myserver", path: "~/notes"))
        XCTAssertEqual(RemoteLocation(parsing: "ubuntu@10.0.0.1:/srv/docs/"), RemoteLocation(host: "ubuntu@10.0.0.1", path: "/srv/docs"))
        XCTAssertEqual(RemoteLocation(parsing: "myserver")?.path, "~")
        XCTAssertEqual(RemoteLocation(parsing: "myserver:")?.path, "~")
        XCTAssertEqual(RemoteLocation(parsing: " myserver:~/a b ")?.displayName, "myserver:~/a b")
    }

    func testRejectsOptionLikeOrOddHosts() {
        XCTAssertNil(RemoteLocation(parsing: "-oProxyCommand=evil:~"))
        XCTAssertNil(RemoteLocation(parsing: "host;rm:~"))
        XCTAssertNil(RemoteLocation(parsing: ":~/x"))
        XCTAssertNil(RemoteLocation(parsing: "a b:~"))
    }

    func testDecodingRevalidates() throws {
        let bad = Data(#"{"host":"-oFoo","path":"~"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(RemoteLocation.self, from: bad))
        let good = try XCTUnwrap(RemoteLocation(parsing: "myserver:~/x"))
        XCTAssertEqual(try JSONDecoder().decode(RemoteLocation.self, from: JSONEncoder().encode(good)), good)
    }

    func testMirrorDirectoryIsStableAndSafe() throws {
        let base = URL(fileURLWithPath: "/tmp/base")
        let location = try XCTUnwrap(RemoteLocation(parsing: "myserver:~/my notes/../x"))
        XCTAssertEqual(location.mirrorDirectory(base: base).path, "/tmp/base/myserver/home_my_notes_.._x")
        XCTAssertEqual(RemoteLocation(parsing: "h:~")?.mirrorDirectory(base: base).lastPathComponent, "home")
        XCTAssertEqual(RemoteLocation(parsing: "h:/")?.mirrorDirectory(base: base).lastPathComponent, "root")
    }

    func testShellQuoting() {
        XCTAssertEqual(RemoteScripts.quote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(RemoteScripts.cd("~"), "cd 2>/dev/null || exit 41")
        XCTAssertEqual(RemoteScripts.cd("~/a b"), #"cd "$HOME"/'a b' 2>/dev/null || exit 41"#)
        XCTAssertEqual(RemoteScripts.cd("/srv"), "cd -- '/srv' 2>/dev/null || exit 41")
    }

    // MARK: - Manifest

    func testManifestParsing() throws {
        let output = """
        ROOT\t/home/ubuntu/notes
        LIST\t.
        LIST\t./sub
        DIR\t./sub
        DIR\t./../escape
        12:1700000000:./a.md
        5:1700000001.5:./sub/b:c.md
        bad line
        3:1:./../escape.md
        3:1:/abs.md
        """
        let manifest = try XCTUnwrap(RemoteManifest.parse(output))
        XCTAssertEqual(manifest.root, "/home/ubuntu/notes")
        XCTAssertEqual(manifest.files, [
            "a.md": RemoteFileStamp(size: 12, mtime: 1_700_000_000),
            "sub/b:c.md": RemoteFileStamp(size: 5, mtime: 1_700_000_001),
        ])
        XCTAssertFalse(manifest.truncated)
        XCTAssertEqual(manifest.listed, ["", "sub"])
        XCTAssertEqual(manifest.folders, ["sub"])
        XCTAssertNil(RemoteManifest.parse("12:1:./a.md"))
    }

    // MARK: - Planning

    func testPlanDownloadsNewChangedAndMissing() {
        let manifest = RemoteManifest(root: "/", files: [
            "new.md": .init(size: 1, mtime: 1),
            "same.md": .init(size: 2, mtime: 2),
            "changed.md": .init(size: 3, mtime: 9),
            "missing.md": .init(size: 4, mtime: 4),
        ], truncated: false)
        var state = RemoteSyncState()
        state.known = ["same.md": .init(size: 2, mtime: 2), "changed.md": .init(size: 3, mtime: 3),
                       "missing.md": .init(size: 4, mtime: 4), "gone.md": .init(size: 5, mtime: 5)]
        let plan = RemoteSyncPlan.make(manifest: manifest, state: state, localExists: { $0 != "missing.md" })
        XCTAssertEqual(plan.downloads, ["changed.md", "missing.md", "new.md"])
        XCTAssertEqual(plan.localDeletions, ["gone.md"])
        XCTAssertEqual(plan.uploads, [])
    }

    func testPlanKeepsPendingAndProtectedFiles() {
        let manifest = RemoteManifest(root: "/", files: ["edited.md": .init(size: 9, mtime: 9), "open.md": .init(size: 9, mtime: 9)], truncated: false)
        var state = RemoteSyncState()
        state.known = ["edited.md": .init(size: 1, mtime: 1), "open.md": .init(size: 1, mtime: 1), "openGone.md": .init(size: 1, mtime: 1)]
        state.pendingUploads = ["edited.md", "brandNew.md"]
        let plan = RemoteSyncPlan.make(manifest: manifest, state: state, localExists: { _ in true }, protected: ["open.md", "openGone.md"])
        XCTAssertEqual(plan.downloads, [])
        XCTAssertEqual(plan.localDeletions, [])
        XCTAssertEqual(plan.uploads, ["brandNew.md", "edited.md"])
    }

    func testTruncatedManifestNeverDeletes() {
        let manifest = RemoteManifest(root: "/", files: [:], truncated: true)
        var state = RemoteSyncState()
        state.known = ["a.md": .init(size: 1, mtime: 1)]
        XCTAssertEqual(RemoteSyncPlan.make(manifest: manifest, state: state, localExists: { _ in true }).localDeletions, [])
    }

    func testSSHConfigHosts() {
        let config = """
        Host staging
          HostName 1.2.3.4
        # Host commented
        Host staging-clone myserver myserver-router
        Host *.internal !bad
        host=lower
        Match host x
        Host myserver
        """
        XCTAssertEqual(SSHConfigHosts.parse(config), ["staging", "staging-clone", "myserver", "myserver-router", "lower"])
    }

    // MARK: - End to end (local sh stands in for the server)

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MDEditorRemote-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.resolvingSymlinksInPath()
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    func testEndToEndMirrorPullPushRenameDelete() async throws {
        let server = try makeTempDir("server")
        let mirrorBase = try makeTempDir("mirror")
        try write("# Hello\n", to: server.appendingPathComponent("hello.md"))
        try write("nested\n", to: server.appendingPathComponent("docs/it's here.md"))
        try write("skip\n", to: server.appendingPathComponent("notes.txt"))
        try write("skip\n", to: server.appendingPathComponent(".hidden/secret.md"))
        try write("skip\n", to: server.appendingPathComponent("node_modules/pkg/README.md"))

        let location = try XCTUnwrap(RemoteLocation(host: "local", path: server.path))
        let sync = RemoteWorkspaceSync(location: location, runner: LocalShellRunner(), mirrorBase: mirrorBase, pollInterval: nil)
        var changedURLs: Set<URL> = []
        sync.onFilesChanged = { changedURLs.formUnion($0) }

        // Pull.
        await sync.sync()
        XCTAssertEqual(sync.status, .idle)
        XCTAssertEqual(sync.resolvedRemotePath, server.path)
        let hello = sync.mirrorRoot.appendingPathComponent("hello.md")
        let nested = sync.mirrorRoot.appendingPathComponent("docs/it's here.md")
        XCTAssertEqual(read(hello), "# Hello\n")
        // Subfolders appear at once; their files arrive on expand.
        XCTAssertTrue(FileManager.default.fileExists(atPath: nested.deletingLastPathComponent().path))
        XCTAssertNil(read(nested))
        sync.load(nested.deletingLastPathComponent())
        await waitUntil { self.read(nested) != nil }
        XCTAssertEqual(read(nested), "nested\n")
        await sync.sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.mirrorRoot.appendingPathComponent("notes.txt").path))
        // Dotfolders are mirrored (the UI hides them), unopened like any other.
        XCTAssertTrue(FileManager.default.fileExists(atPath: sync.mirrorRoot.appendingPathComponent(".hidden").path))
        XCTAssertNil(read(sync.mirrorRoot.appendingPathComponent(".hidden/secret.md")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sync.mirrorRoot.appendingPathComponent("node_modules").path))
        XCTAssertEqual(changedURLs.map(\.lastPathComponent).sorted(), [".hidden", "docs", "hello.md", "it's here.md"])

        // Unchanged server: nothing changes locally.
        changedURLs = []
        await sync.sync()
        XCTAssertTrue(changedURLs.isEmpty)

        // Push: local save of an existing and a brand-new nested file.
        try write("# Edited\n", to: hello)
        sync.didWriteLocally(hello)
        let created = sync.mirrorRoot.appendingPathComponent("new/deep/file.md")
        try write("new\n", to: created)
        sync.didWriteLocally(created)
        await sync.sync() // queued behind the uploads
        XCTAssertEqual(read(server.appendingPathComponent("hello.md")), "# Edited\n")
        XCTAssertEqual(read(server.appendingPathComponent("new/deep/file.md")), "new\n")
        XCTAssertEqual(sync.pendingUploadCount, 0)
        XCTAssertEqual(read(hello), "# Edited\n", "our own upload must not bounce back")

        // Server-side change and deletion are pulled.
        try write("# From server, longer\n", to: server.appendingPathComponent("hello.md"))
        try FileManager.default.removeItem(at: server.appendingPathComponent("docs/it's here.md"))
        await sync.sync()
        XCTAssertEqual(read(hello), "# From server, longer\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.path))

        // A protected (open + dirty) file is not overwritten.
        sync.protectedFiles = { [hello] }
        try write("# Server again, even longer\n", to: server.appendingPathComponent("hello.md"))
        await sync.sync()
        XCTAssertEqual(read(hello), "# From server, longer\n")
        sync.protectedFiles = { [] }

        // Rename and delete go to the server first.
        let renamed = try await sync.rename(hello, to: "renamed.md")
        XCTAssertEqual(renamed.lastPathComponent, "renamed.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: server.appendingPathComponent("renamed.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.appendingPathComponent("hello.md").path))
        try await sync.deleteFile(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.appendingPathComponent("renamed.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
    }

    /// Every folder opens however big the tree is, through the same path the
    /// sidebar uses (expand → load → rescan), symlinked folders included.
    func testExpandingFoldersLoadsThemOnDemand() async throws {
        let server = try makeTempDir("server")
        try write("deep\n", to: server.appendingPathComponent("a/b/deep.md"))
        try write("linked\n", to: server.appendingPathComponent(".store/linked.md"))
        try FileManager.default.createSymbolicLink(
            at: server.appendingPathComponent("link"), withDestinationURL: server.appendingPathComponent(".store"))
        try FileManager.default.createDirectory(at: server.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let sync = RemoteWorkspaceSync(
            location: try XCTUnwrap(RemoteLocation(host: "local", path: server.path)),
            runner: LocalShellRunner(), mirrorBase: try makeTempDir("mirror"), pollInterval: nil)
        let workspace = WorkspaceModel(watchingEnabled: false)
        workspace.openWorkspace(at: sync.mirrorRoot)
        workspace.onExpand = { sync.load($0) }
        sync.onFilesChanged = { urls in
            for folder in Set(urls.map { $0.deletingLastPathComponent() }) { workspace.rescan(directory: folder) }
        }
        await sync.sync()
        XCTAssertEqual(workspace.nodes.map(\.name), ["a", "empty", "link"])

        workspace.setExpanded(workspace.nodes[0], true)
        await waitUntil { workspace.nodes[0].children?.isEmpty == false }
        let b = try XCTUnwrap(workspace.nodes[0].children?.first)
        workspace.setExpanded(b, true)
        await waitUntil { b.children?.isEmpty == false }
        XCTAssertEqual(b.children?.map(\.name), ["deep.md"])

        workspace.setExpanded(workspace.nodes[2], true)
        await waitUntil { workspace.nodes[2].children?.isEmpty == false }
        XCTAssertEqual(workspace.nodes[2].children?.map(\.name), ["linked.md"])

        // Hidden folders show and load once asked for, and hiding them
        // again doesn't touch the files.
        workspace.showsHiddenFiles = true
        let store = try XCTUnwrap(workspace.nodes.first { $0.name == ".store" })
        workspace.setExpanded(store, true)
        await waitUntil { store.children?.isEmpty == false }
        XCTAssertEqual(store.children?.map(\.name), ["linked.md"])
        workspace.showsHiddenFiles = false
        XCTAssertEqual(workspace.nodes.map(\.name), ["a", "empty", "link"])
        XCTAssertFalse(workspace.expandedURLs.contains(store.url))
        await sync.sync()
        XCTAssertEqual(read(sync.mirrorRoot.appendingPathComponent(".store/linked.md")), "linked\n")

        // A new local folder survives; a folder deleted remotely goes away,
        // unless it holds an edit that hasn't been uploaded.
        try FileManager.default.createDirectory(at: sync.mirrorRoot.appendingPathComponent("mine"), withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: server.appendingPathComponent("a"))
        let open = sync.mirrorRoot.appendingPathComponent("a/b/deep.md")
        sync.protectedFiles = { [open] }
        await sync.sync()
        XCTAssertEqual(read(open), "deep\n")
        sync.protectedFiles = { [] }
        await sync.sync()
        XCTAssertEqual(workspace.nodes.map(\.name), ["empty", "link", "mine"])
    }

    func testSyncStateFromOlderVersionStillLoads() throws {
        let old = Data(#"{"known":{"a.md":{"size":1,"mtime":2},"x/y/b.md":{"size":1,"mtime":2}},"pendingUploads":["b.md"]}"#.utf8)
        let state = try JSONDecoder().decode(RemoteSyncState.self, from: old)
        XCTAssertEqual(state.pendingUploads, ["b.md"])
        XCTAssertEqual(state.known.count, 2)
        XCTAssertEqual(state.knownFolders, ["x", "x/y"], "folders gone from the server can be cleaned up")
    }

    /// Unlisted folders say nothing about their files.
    func testPlanOnlyDeletesInsideListedFolders() {
        let manifest = RemoteManifest(root: "/", files: [:], truncated: false, listed: [""], folders: ["sub"])
        var state = RemoteSyncState()
        state.known = ["gone.md": .init(size: 1, mtime: 1), "sub/kept.md": .init(size: 1, mtime: 1)]
        state.knownFolders = ["sub", "old", "sub/unknown"]
        let plan = RemoteSyncPlan.make(manifest: manifest, state: state, localExists: { _ in true })
        XCTAssertEqual(plan.localDeletions, ["gone.md"])
        XCTAssertEqual(plan.folderDeletions, ["old"])
    }

    /// Pasted absolute paths and paths to files open the right folder.
    func testResolvesTypedPaths() async throws {
        XCTAssertEqual(RemoteLocation(parsing: "h:~//srv/docs")?.path, "/srv/docs")
        let server = try makeTempDir("server")
        try write("x\n", to: server.appendingPathComponent("my docs/a.md"))
        let folder = server.appendingPathComponent("my docs").path
        func resolve(_ path: String) async throws -> RemoteTarget {
            try await RemoteTarget.resolve(try XCTUnwrap(RemoteLocation(host: "local", path: path)), runner: LocalShellRunner())
        }
        let expected = try XCTUnwrap(RemoteLocation(host: "local", path: folder))
        for path in [folder, "~" + folder, String(folder.dropFirst()), "~/" + folder] {
            let target = try await resolve(path)
            XCTAssertEqual(target.fileName, nil, path)
            XCTAssertTrue(target.folder.path.hasSuffix("my docs"), path)
        }
        let file = try await resolve(folder + "/a.md")
        XCTAssertEqual(file.fileName, "a.md")
        XCTAssertEqual(file.folder.folderName, expected.folderName)
        let home = try await resolve("~")
        XCTAssertEqual(home.folder.path, "~")
        do {
            _ = try await resolve("/not/here")
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? RemoteError, .folderNotFound("/not/here")) }
    }

    func testMissingFolderReportsError() async throws {
        let mirrorBase = try makeTempDir("mirror")
        let location = try XCTUnwrap(RemoteLocation(host: "local", path: "/definitely/not/here"))
        let sync = RemoteWorkspaceSync(location: location, runner: LocalShellRunner(), mirrorBase: mirrorBase, pollInterval: nil)
        await sync.sync()
        guard case .failed(let message) = sync.status else { return XCTFail("expected failure") }
        XCTAssertTrue(message.contains("doesn’t exist"), message)
    }

    func testFailedUploadStaysPendingAndRetries() async throws {
        let server = try makeTempDir("server")
        let mirrorBase = try makeTempDir("mirror")
        let location = try XCTUnwrap(RemoteLocation(host: "local", path: server.path))
        let runner = FlakyRunner()
        let sync = RemoteWorkspaceSync(location: location, runner: runner, mirrorBase: mirrorBase, pollInterval: nil)
        let file = sync.mirrorRoot.appendingPathComponent("offline.md")
        try write("draft\n", to: file)
        runner.offline = true
        sync.didWriteLocally(file)
        await sync.sync()
        XCTAssertEqual(sync.pendingUploadCount, 1)
        runner.offline = false
        await sync.sync()
        XCTAssertEqual(sync.pendingUploadCount, 0)
        XCTAssertEqual(read(server.appendingPathComponent("offline.md")), "draft\n")
    }
}

/// Local runner that can pretend the connection is down.
private final class FlakyRunner: RemoteCommandRunner, @unchecked Sendable {
    var offline = false
    func run(script: String, input: Data?) async throws -> Data {
        if offline { throw RemoteError.connectionFailed("offline") }
        return try await LocalShellRunner().run(script: script, input: input)
    }
}
