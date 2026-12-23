import AppKit

/// File ▸ Connect to SSH Folder… and the remote-workspace flows: the
/// workspace becomes a local mirror of the remote folder (see
/// `RemoteWorkspaceSync`), so the sidebar and editor work unchanged.
extension AppState {
    private static let recentsKey = "remote.recentLocations"
    private static let maxRecents = 10

    /// Recently connected locations, most recent first.
    var recentRemoteLocations: [RemoteLocation] {
        (userDefaults.stringArray(forKey: Self.recentsKey) ?? []).compactMap(RemoteLocation.init(parsing:))
    }

    private func noteRecentRemote(_ location: RemoteLocation) {
        var list = recentRemoteLocations.map(\.displayName).filter { $0 != location.displayName }
        list.insert(location.displayName, at: 0)
        userDefaults.set(Array(list.prefix(Self.maxRecents)), forKey: Self.recentsKey)
    }

    /// Asks for `host:folder` (suggesting recents and `~/.ssh/config`
    /// aliases) and connects.
    @MainActor func requestConnectToRemoteFolder() {
        let alert = NSAlert()
        alert.messageText = "Connect to SSH Folder"
        alert.informativeText = "Enter a host from your SSH config (or user@host) and a folder, e.g. myserver:~/notes. Markdown files are mirrored locally and saves upload back to the server."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        let field = NSComboBox(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        let recents = recentRemoteLocations.map(\.displayName)
        let configured = SSHTransport.configuredHosts().map { "\($0):~" }.filter { !recents.contains($0) }
        field.addItems(withObjectValues: recents + configured)
        field.completes = true
        field.numberOfVisibleItems = 12
        field.placeholderString = "host:~/folder"
        field.stringValue = recents.first ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let location = RemoteLocation(parsing: field.stringValue) else {
            let invalid = NSAlert()
            invalid.messageText = "“\(field.stringValue)” isn’t a valid SSH location."
            invalid.informativeText = "Use host:folder, for example myserver:~/notes."
            invalid.runModal()
            return
        }
        Task { await connect(to: location) }
    }

    /// Checks on the server what `location` points to, then opens it: a
    /// folder becomes the workspace; for a file, its folder does and the
    /// file opens. Failures are reported before anything changes.
    @MainActor private func connect(to location: RemoteLocation) async {
        do {
            let target = try await RemoteTarget.resolve(location, runner: SSHTransport(host: location.host))
            guard prepareForWorkspaceSwitch() else { return }
            openRemoteWorkspace(target.folder)
            guard let fileName = target.fileName, let sync = remoteSync else { return }
            await sync.sync()
            let url = sync.localURL(for: fileName)
            guard remoteSync === sync, FileTreeModel.isMarkdownFile(url),
                  FileManager.default.fileExists(atPath: url.path) else { return }
            requestOpenDocument(at: url)
        } catch {
            presentError(error, message: "Couldn’t open “\(location.displayName)”.")
        }
    }

    /// Opens (or re-opens) the mirror of `location` as the workspace and
    /// starts syncing it.
    @MainActor func openRemoteWorkspace(_ location: RemoteLocation) {
        if let remoteSync, remoteSync.location == location {
            Task { await remoteSync.sync() }
            return
        }
        let sync = RemoteWorkspaceSync(location: location, runner: SSHTransport(host: location.host))
        sync.protectedFiles = { [weak self] in
            guard let self, self.hasDocument, self.document.isDirty, let url = self.document.fileURL else { return [] }
            return [url]
        }
        sync.onFilesChanged = { [weak self] urls in
            self?.remoteFilesChanged(urls)
        }
        // openWorkspace stops any previous remote sync (different mirror).
        remoteSync?.stop()
        remoteSync = nil
        openWorkspace(at: sync.mirrorRoot)
        remoteSync = sync
        workspace.onExpand = { [weak self] url in self?.remoteSync?.load(url) }
        noteRecentRemote(location)
        persistSession()
        sync.start()
    }

    /// Sidebar ↻: pull now.
    @MainActor func refreshRemoteWorkspace() {
        guard let remoteSync else { return }
        Task { await remoteSync.sync() }
    }

    /// After a pull: refresh the tree and reload the open document when it
    /// changed on the server and has no local edits.
    @MainActor private func remoteFilesChanged(_ urls: Set<URL>) {
        if let root = workspaceRoot {
            for directory in Set(urls.map { $0.deletingLastPathComponent() }) where directory.path.hasPrefix(root.path) {
                workspace.rescan(directory: directory)
            }
            workspace.rescan(directory: root)
        }
        guard hasDocument, !document.isDirty, let fileURL = document.fileURL, urls.contains(fileURL),
              let source = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        document.loadMarkdown(source)
        document.isDirty = false
    }

    /// Rename on the server, then locally.
    @MainActor func remoteRename(_ node: FileTreeNode, to newName: String, sync: RemoteWorkspaceSync) {
        Task {
            do {
                let newURL = try await sync.rename(node.url, to: newName)
                remapOpenDocument(from: node.url, to: newURL)
                workspace.rescan(directory: node.url.deletingLastPathComponent())
                workspace.reveal(newURL)
                persistSession()
            } catch {
                presentError(error, message: "Couldn’t rename “\(node.name)” on \(sync.location.host).")
            }
        }
    }

    /// Permanent delete on the server (there's no remote Trash), files only.
    @MainActor func remoteDelete(_ node: FileTreeNode, sync: RemoteWorkspaceSync) {
        guard !node.isFolder else {
            let alert = NSAlert()
            alert.messageText = "Folders on \(sync.location.host) can’t be deleted from MDEditor."
            alert.informativeText = "Only Markdown files are mirrored, so the folder may contain other files. Delete it on the server instead."
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Delete “\(node.name)” from \(sync.location.host)?"
        alert.informativeText = "The file is deleted on the server permanently. This can’t be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                try await sync.deleteFile(node.url)
                if document.fileURL == node.url {
                    document.fileURL = nil
                    document.isDirty = true
                }
                workspace.rescan(directory: node.url.deletingLastPathComponent())
                persistSession()
            } catch {
                presentError(error, message: "Couldn’t delete “\(node.name)” on \(sync.location.host).")
            }
        }
    }
}
