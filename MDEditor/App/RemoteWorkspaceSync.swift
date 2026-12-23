import Foundation
import Observation

/// Mirrors a remote SSH folder's Markdown files into a local folder in the
/// app container and keeps the two in step.
///
/// Why a mirror: every other part of the app (tree, watcher, editor, image
/// loading, session restore) works on file URLs. Mirroring keeps all of it
/// unchanged — the sidebar simply opens the mirror folder as its workspace.
///
/// - Folders load on demand: the root on connect, any other folder when the
///   sidebar expands it (`load`). Unopened folders exist as empty local
///   folders, so a tree of any size opens quickly.
/// - Pull: list the loaded folders (size + mtime), download what changed in
///   one tar stream, drop what vanished. Runs on connect, on Refresh, and
///   every `pollInterval` while connected.
/// - Push: a local save calls `didWriteLocally`; the file uploads right
///   away. A failed upload stays pending (persisted) and retries on the
///   next sync — the local edit wins over the remote copy.
///
/// Every remote operation is serialized through one queue.
@MainActor @Observable
final class RemoteWorkspaceSync {
    enum Status: Equatable {
        case idle
        case syncing
        case failed(String)
    }

    let location: RemoteLocation

    /// Local mirror folder (the workspace root while connected).
    let mirrorRoot: URL

    private(set) var status: Status = .idle
    private(set) var lastSynced: Date?

    /// Absolute remote path, known after the first successful listing.
    private(set) var resolvedRemotePath: String?

    /// Folders listed at least once this session ("" is the root); every
    /// sync refreshes them.
    private(set) var loadedFolders: Set<String> = []

    /// Folders to refresh; `loadedFolders` plus those still being fetched.
    @ObservationIgnored private var requestedFolders: Set<String> = [""]

    /// True when a loaded folder has more than `RemoteScripts.maxFiles`.
    private(set) var isTruncated = false

    /// Files saved locally that haven't reached the server yet.
    var pendingUploadCount: Int { state.pendingUploads.count }

    /// Called after a sync changed mirror files (downloaded or deleted).
    @ObservationIgnored var onFilesChanged: ((Set<URL>) -> Void)?

    /// Relative paths the pull must not overwrite (open, unsaved edits).
    @ObservationIgnored var protectedFiles: () -> Set<URL> = { [] }

    @ObservationIgnored private let runner: RemoteCommandRunner
    @ObservationIgnored private let stateFile: URL
    @ObservationIgnored private let pollInterval: Duration?
    private var state = RemoteSyncState()
    @ObservationIgnored private var queueTail: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// Where mirrors live: `Application Support/Remote` in the container.
    static var defaultMirrorBase: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Remote", isDirectory: true)
    }

    init(
        location: RemoteLocation,
        runner: RemoteCommandRunner,
        mirrorBase: URL = RemoteWorkspaceSync.defaultMirrorBase,
        pollInterval: Duration? = .seconds(60)
    ) {
        self.location = location
        self.runner = runner
        self.pollInterval = pollInterval
        mirrorRoot = location.mirrorDirectory(base: mirrorBase).standardizedFileURL
        stateFile = mirrorRoot.deletingLastPathComponent()
            .appendingPathComponent(mirrorRoot.lastPathComponent + ".sync-state.json")
        try? FileManager.default.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: stateFile),
           let saved = try? JSONDecoder().decode(RemoteSyncState.self, from: data) {
            state = saved
        }
    }

    // MARK: - Lifecycle

    /// First sync, then periodic pulls.
    func start() {
        Task { await sync() }
        guard let pollInterval, pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard !Task.isCancelled, let self else { return }
                await self.sync()
            }
        }
    }

    /// Stops polling (in-flight work finishes; the mirror stays on disk).
    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// The sidebar expanded `url`: fetch its contents if this is the first
    /// time (later changes arrive with the regular syncs).
    func load(_ url: URL) {
        guard let relative = relativePath(for: url), requestedFolders.insert(relative).inserted else { return }
        Task { await sync(folders: [relative]) }
    }

    /// True until an expanded folder's first listing arrives.
    func isLoading(_ url: URL) -> Bool {
        guard status == .syncing, let relative = relativePath(for: url) else { return false }
        return !loadedFolders.contains(relative)
    }

    // MARK: - Path mapping

    /// `mirrorRoot/a/b.md` → `a/b.md`; nil outside the mirror.
    func relativePath(for url: URL) -> String? {
        let rootPath = mirrorRoot.path.hasSuffix("/") ? mirrorRoot.path : mirrorRoot.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return nil }
        let relative = String(path.dropFirst(rootPath.count))
        return RemoteScripts.isSafeRelativePath(relative) ? relative : nil
    }

    func localURL(for relative: String) -> URL {
        mirrorRoot.appendingPathComponent(relative).standardizedFileURL
    }

    func contains(_ url: URL) -> Bool { relativePath(for: url) != nil }

    // MARK: - Sync (pull + pending pushes)

    /// One full round: listing, downloads, deletions, pending uploads.
    /// `folders` limits the listing (nil = every folder opened so far).
    func sync(folders: Set<String>? = nil) async {
        await enqueue { [self] in
            status = .syncing
            do {
                try await performSync(folders: folders ?? requestedFolders)
                status = .idle
                lastSynced = Date()
            } catch RemoteError.folderNotFound {
                status = .failed(RemoteError.folderNotFound(location.path).localizedDescription)
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    private func performSync(folders: Set<String>) async throws {
        let request = folders.sorted().map { $0.isEmpty ? "." : "./" + $0 }.joined(separator: "\n") + "\n"
        let output = try await runner.run(script: RemoteScripts.manifest(path: location.path), input: Data(request.utf8))
        guard let manifest = RemoteManifest.parse(String(decoding: output, as: UTF8.self)) else {
            throw RemoteError.unexpectedOutput
        }
        resolvedRemotePath = manifest.root
        isTruncated = manifest.truncated
        let protected = Set(protectedFiles().compactMap(relativePath(for:)))
        let plan = RemoteSyncPlan.make(
            manifest: manifest,
            state: state,
            localExists: { FileManager.default.fileExists(atPath: self.localURL(for: $0).path) },
            protected: protected
        )
        // Folders first, so the tree is browsable while files download.
        let newFolders = createFolders(manifest.folders)
        state.knownFolders.formUnion(manifest.folders)
        if !newFolders.isEmpty { onFilesChanged?(newFolders) }
        var changed: Set<URL> = []
        for folder in plan.folderDeletions {
            let url = localURL(for: folder)
            try? FileManager.default.removeItem(at: url)
            forget(folder)
            changed.insert(url)
        }
        if !plan.downloads.isEmpty {
            changed.formUnion(try await download(plan.downloads, manifest: manifest))
        }
        for relative in plan.localDeletions {
            let url = localURL(for: relative)
            try? FileManager.default.removeItem(at: url)
            state.known.removeValue(forKey: relative)
            changed.insert(url)
        }
        for relative in plan.uploads {
            try? await performUpload(relative)
        }
        saveState()
        // Also marks folders that are gone, so they don't read as loading.
        loadedFolders.formUnion(folders)
        if !changed.isEmpty { onFilesChanged?(changed) }
    }

    /// Creates the local stand-ins for remote folders; returns the new ones.
    private func createFolders(_ folders: Set<String>) -> Set<URL> {
        var created: Set<URL> = []
        for folder in folders {
            let url = localURL(for: folder)
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            if (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil {
                created.insert(url)
            }
        }
        return created
    }

    /// Drops everything remembered about a folder that no longer exists.
    private func forget(_ folder: String) {
        let gone: (String) -> Bool = { $0 == folder || $0.hasPrefix(folder + "/") }
        state.known = state.known.filter { !gone($0.key) }
        state.knownFolders = state.knownFolders.filter { !gone($0) }
        requestedFolders = requestedFolders.filter { !gone($0) }
        loadedFolders = loadedFolders.filter { !gone($0) }
    }

    /// Downloads `files` in one tar stream, unpacks into a staging folder
    /// and moves each regular file into the mirror. Returns the changed URLs.
    private func download(_ files: [String], manifest: RemoteManifest) async throws -> Set<URL> {
        let list = files.map { "./" + $0 }.joined(separator: "\n") + "\n"
        let archive = try await runner.run(script: RemoteScripts.download(path: location.path), input: Data(list.utf8))
        let fileManager = FileManager.default
        let staging = fileManager.temporaryDirectory.appendingPathComponent("mdeditor-sync-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: staging) }
        let archiveURL = staging.appendingPathComponent("download.tar")
        try archive.write(to: archiveURL)
        let extracted = staging.appendingPathComponent("files", isDirectory: true)
        try fileManager.createDirectory(at: extracted, withIntermediateDirectories: true)
        // bsdtar refuses absolute and `..` paths and won't extract through
        // symlinks by default (no -P).
        let result = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/tar"),
            arguments: ["-xf", archiveURL.path, "-C", extracted.path],
            input: nil,
            timeout: 120
        )
        if result.status != 0 && !archive.isEmpty {
            throw RemoteError.commandFailed(status: result.status, message: "Couldn’t unpack the downloaded files.")
        }
        let extractedRoot = extracted.resolvingSymlinksInPath().path + "/"
        var changed: Set<URL> = []
        for relative in files {
            let source = extracted.appendingPathComponent(relative)
            let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true,
                  source.resolvingSymlinksInPath().path.hasPrefix(extractedRoot),
                  let data = try? Data(contentsOf: source) else { continue }
            let destination = localURL(for: relative)
            // Skip identical content (no needless watcher churn / reloads).
            if (try? Data(contentsOf: destination)) != data {
                try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
                changed.insert(destination)
            }
            state.known[relative] = manifest.files[relative]
        }
        return changed
    }

    // MARK: - Push

    /// A file in the mirror was written locally (save, autosave, new file):
    /// mark it pending and upload it.
    func didWriteLocally(_ url: URL) {
        guard let relative = relativePath(for: url) else { return }
        state.pendingUploads.insert(relative)
        saveState()
        Task {
            await enqueue { [self] in
                // A sync queued ahead of us may already have pushed it;
                // uploading again could clobber a newer server change.
                guard state.pendingUploads.contains(relative) else { return }
                do {
                    try await performUpload(relative)
                    if case .failed = status { status = .idle }
                } catch {
                    status = .failed("Upload failed — will retry. \(error.localizedDescription)")
                }
                saveState()
            }
        }
    }

    private func performUpload(_ relative: String) async throws {
        let url = localURL(for: relative)
        guard let data = try? Data(contentsOf: url) else {
            // Gone locally (deleted/renamed): nothing to push.
            state.pendingUploads.remove(relative)
            return
        }
        let output = try await runner.run(
            script: RemoteScripts.upload(path: location.path, relative: relative),
            input: data
        )
        state.pendingUploads.remove(relative)
        if let stamp = RemoteScripts.stamp(fromLine: String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
            state.known[relative] = stamp
        }
    }

    // MARK: - Remote file operations (sidebar)

    /// Renames on the server first, then in the mirror. Returns the new URL.
    func rename(_ url: URL, to newName: String) async throws -> URL {
        guard let from = relativePath(for: url) else { throw RemoteError.unexpectedOutput }
        let parent = (from as NSString).deletingLastPathComponent
        let to = parent.isEmpty ? newName : parent + "/" + newName
        guard RemoteScripts.isSafeRelativePath(to) else { throw RemoteError.unexpectedOutput }
        try await enqueueThrowing { [self] in
            _ = try await runner.run(script: RemoteScripts.rename(path: location.path, from: from, to: to), input: nil)
        }
        let destination = localURL(for: to)
        try FileManager.default.moveItem(at: url, to: destination)
        // Re-key everything under the old path.
        for key in Array(state.known.keys) where key == from || key.hasPrefix(from + "/") {
            state.known[to + key.dropFirst(from.count)] = state.known.removeValue(forKey: key)
        }
        for key in state.pendingUploads where key == from || key.hasPrefix(from + "/") {
            state.pendingUploads.remove(key)
            state.pendingUploads.insert(to + key.dropFirst(from.count))
        }
        let move: (String) -> String = {
            $0 == from || $0.hasPrefix(from + "/") ? to + $0.dropFirst(from.count) : $0
        }
        state.knownFolders = Set(state.knownFolders.map(move))
        requestedFolders = Set(requestedFolders.map(move))
        loadedFolders = Set(loadedFolders.map(move))
        saveState()
        return destination
    }

    /// Permanently deletes one file on the server, then in the mirror.
    func deleteFile(_ url: URL) async throws {
        guard let relative = relativePath(for: url) else { throw RemoteError.unexpectedOutput }
        try await enqueueThrowing { [self] in
            _ = try await runner.run(script: RemoteScripts.deleteFile(path: location.path, relative: relative), input: nil)
        }
        try? FileManager.default.removeItem(at: url)
        state.known.removeValue(forKey: relative)
        state.pendingUploads.remove(relative)
        saveState()
    }

    // MARK: - Queue + persistence

    private func enqueue(_ work: @escaping @MainActor () async -> Void) async {
        let previous = queueTail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        queueTail = task
        await task.value
    }

    private func enqueueThrowing(_ work: @escaping @MainActor () async throws -> Void) async throws {
        var failure: Error?
        await enqueue {
            do { try await work() } catch { failure = error }
        }
        if let failure { throw failure }
    }

    private func saveState() {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }
}

/// What a typed `host:path` points to on the server.
struct RemoteTarget: Equatable, Sendable {
    /// The folder to open, spelled canonically (`~/…` under the home).
    var folder: RemoteLocation
    /// Set when the path named a file inside `folder`.
    var fileName: String?

    static func resolve(_ location: RemoteLocation, runner: RemoteCommandRunner) async throws -> RemoteTarget {
        let output: Data
        do {
            output = try await runner.run(script: RemoteScripts.resolve(path: location.path), input: nil)
        } catch RemoteError.folderNotFound {
            throw RemoteError.folderNotFound(location.path)
        }
        // The last line: a login shell may print a banner first.
        let line = String(decoding: output, as: UTF8.self).split(separator: "\n").last ?? ""
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let folder = RemoteLocation(host: location.host, path: parts[1]) else {
            throw RemoteError.unexpectedOutput
        }
        switch (parts[0], parts.count) {
        case ("DIR", 2): return RemoteTarget(folder: folder)
        case ("FILE", 3): return RemoteTarget(folder: folder, fileName: parts[2])
        default: throw RemoteError.unexpectedOutput
        }
    }
}
