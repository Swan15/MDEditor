import Foundation
import Observation

/// Drives the connect window: walks a server's folders one level at a time
/// and decides what "Open" opens. Nothing is mirrored while browsing.
@MainActor @Observable
final class RemoteFolderBrowser {
    struct Entry: Identifiable, Equatable {
        let name: String
        let isFolder: Bool
        var id: String { name }
    }

    /// The location field (`host:folder`); browsing keeps it up to date.
    var address: String

    /// Name of the highlighted entry in the current folder.
    var selection: String?

    /// The folder being shown; nil until a listing succeeds.
    private(set) var location: RemoteLocation?
    /// Subfolders first, then Markdown files (dotfiles per the setting).
    var entries: [Entry] {
        settings.showHiddenFiles ? allEntries : allEntries.filter { !$0.name.hasPrefix(".") }
    }
    private var allEntries: [Entry] = []

    /// The shared preferences (the sheet's Show Hidden Files checkbox).
    let settings: AppSettings
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    /// Recent locations and `~/.ssh/config` hosts, offered in the menu.
    let recents: [RemoteLocation]
    let hosts: [String]

    /// Absolute path of `location` (to go up from `~`).
    private var absolutePath: String?
    /// Only the newest request may publish its result.
    private var generation = 0
    @ObservationIgnored private let makeRunner: (String) -> RemoteCommandRunner

    init(
        recents: [RemoteLocation],
        hosts: [String],
        settings: AppSettings,
        makeRunner: @escaping (String) -> RemoteCommandRunner = { SSHTransport(host: $0) }
    ) {
        self.recents = recents
        self.hosts = hosts
        self.settings = settings
        self.makeRunner = makeRunner
        address = recents.first?.displayName ?? hosts.first.map { "\($0):~" } ?? ""
    }

    /// True when the field holds something other than the folder shown.
    var isAddressEdited: Bool {
        address.trimmingCharacters(in: .whitespaces) != (location?.displayName ?? "")
    }

    /// What "Open" opens: the highlighted entry, else the folder shown.
    var target: RemoteLocation? {
        guard let location, !isLoading, !isAddressEdited else { return nil }
        // A highlight that just got hidden no longer counts.
        guard let selection, entries.contains(where: { $0.name == selection }) else { return location }
        return child(selection, of: location)
    }

    /// The folder above the one shown; nil at `/`.
    var parent: RemoteLocation? {
        guard let location, let absolutePath, absolutePath != "/" else { return nil }
        let path = location.path == "~" || !location.path.contains("/") ? absolutePath : location.path
        return RemoteLocation(host: location.host, path: (path as NSString).deletingLastPathComponent)
    }

    /// Shows the folder typed in the field.
    func goToAddress() async {
        guard let typed = RemoteLocation(parsing: address) else {
            generation += 1
            isLoading = false
            show(nil, entries: [])
            errorMessage = address.trimmingCharacters(in: .whitespaces).isEmpty
                ? "Enter a server, for example myserver or user@host."
                : "“\(address)” isn’t a valid SSH location. Use host:folder, for example myserver:~/notes."
            return
        }
        await go(to: typed)
    }

    func goUp() async {
        if let parent { await go(to: parent) }
    }

    /// Enters a subfolder (no-op for files).
    func enter(_ name: String) async {
        guard let location, entries.contains(where: { $0.name == name && $0.isFolder }),
              let folder = child(name, of: location) else { return }
        await go(to: folder)
    }

    /// Lists `destination`. A path to a file shows its folder with the file
    /// highlighted.
    func go(to destination: RemoteLocation) async {
        generation += 1
        let request = generation
        address = destination.displayName
        selection = nil
        errorMessage = nil
        isLoading = true
        do {
            let runner = makeRunner(destination.host)
            let found = try await RemoteTarget.resolve(destination, runner: runner)
            let output = try await runner.run(script: RemoteScripts.manifest(path: found.folder.path), input: Data(".\n".utf8))
            guard let manifest = RemoteManifest.parse(String(decoding: output, as: UTF8.self)), manifest.listed.contains("") else {
                throw RemoteError.unexpectedOutput
            }
            guard request == generation else { return }
            absolutePath = manifest.root
            show(found.folder, entries: Self.entries(from: manifest))
            address = found.folder.displayName
            if let file = found.fileName, entries.contains(where: { $0.name == file }) { selection = file }
        } catch {
            guard request == generation else { return }
            show(nil, entries: [])
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func show(_ location: RemoteLocation?, entries: [Entry]) {
        self.location = location
        allEntries = entries
        selection = nil
        if location == nil { absolutePath = nil }
    }

    private func child(_ name: String, of folder: RemoteLocation) -> RemoteLocation? {
        RemoteLocation(host: folder.host, path: folder.path == "/" ? "/" + name : folder.path + "/" + name)
    }

    private static func entries(from manifest: RemoteManifest) -> [Entry] {
        func sorted(_ names: some Sequence<String>) -> [String] {
            names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        return sorted(manifest.folders).map { Entry(name: $0, isFolder: true) }
            + sorted(manifest.files.keys).map { Entry(name: $0, isFolder: false) }
    }
}
