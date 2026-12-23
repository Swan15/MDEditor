import SwiftUI

/// Folder-mode sidebar: a VSCode-style welcome state without a workspace,
/// and the workspace file tree (folders + Markdown files) with one open.
struct SidebarView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Group {
            if appState.workspaceRoot != nil {
                WorkspaceSidebarView()
            } else {
                WelcomeSidebarView()
            }
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
    }
}

/// No-workspace state: the two ways in, VSCode-welcome style.
private struct WelcomeSidebarView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "folder")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No Folder Opened")
                .font(.headline)
            Text("Open a folder to browse your Markdown files, or work with a single document.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Folder…") { appState.requestOpenFolder() }
            Button("Open File…") { appState.requestOpenDocument() }
            Button("Connect to SSH Folder…") { appState.requestConnectToRemoteFolder() }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

/// The workspace tree: root header (name + close) above the file list.
private struct WorkspaceSidebarView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        VStack(spacing: 0) {
            header
            if let remote = appState.remoteSync {
                RemoteStatusLine(sync: remote)
            }
            Divider()
            ScrollViewReader { proxy in
                List {
                    // Reading `revision` forces a rebuild on deep tree changes.
                    let _ = appState.workspace.revision
                    if appState.workspace.nodes.isEmpty {
                        Text("No Markdown files")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(appState.workspace.nodes) { node in
                            SidebarNodeRow(node: node)
                        }
                    }
                }
                .listStyle(.sidebar)
                .onChange(of: appState.workspace.lastRevealedURL) { _, url in
                    guard let url else { return }
                    // Expansion lands first; scroll once rows exist.
                    DispatchQueue.main.async {
                        proxy.scrollTo(url, anchor: .center)
                    }
                }
            }
        }
    }

    /// Root name + the close-workspace affordance (back to single-file mode).
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: appState.remoteSync == nil ? "folder.fill" : "server.rack")
                .foregroundStyle(Color.accentColor)
            Text(appState.remoteSync?.location.displayName ?? appState.workspaceRoot?.lastPathComponent ?? "")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(appState.remoteSync.map { "\($0.location.host):\($0.resolvedRemotePath ?? $0.location.path)" } ?? appState.workspaceRoot?.path ?? "")
            Spacer()
            if let remote = appState.remoteSync {
                Button {
                    appState.refreshRemoteWorkspace()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(remote.status == .syncing)
                .help("Sync Now")
            }
            Button {
                appState.closeWorkspace()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Close Folder")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// One tree row. Folders are disclosure groups that load lazily on expand;
/// files open on click and highlight while they're the current document.
private struct SidebarNodeRow: View {
    @Environment(AppState.self) private var appState
    let node: FileTreeNode

    /// True while this file is the one open in the editor.
    private var isCurrentFile: Bool {
        appState.document.fileURL == node.url
    }

    var body: some View {
        if node.isFolder {
            DisclosureGroup(isExpanded: expansion) {
                ForEach(node.children ?? []) { child in
                    SidebarNodeRow(node: child)
                }
                // Remote folders load on expand: say so instead of
                // looking like the click did nothing.
                if let remote = appState.remoteSync, node.children?.isEmpty ?? true {
                    Text(remote.isLoading(node.url) ? "Loading…" : "No Markdown files")
                        .foregroundStyle(.secondary)
                }
            } label: {
                // VSCode: a tap anywhere on a folder row toggles it — the
                // chevron alone is too small a target (it still works too).
                Button {
                    appState.workspace.setExpanded(node, !isExpanded)
                } label: {
                    rowLabel(icon: "folder", tint: .accentColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .contextMenu { contextMenuItems }
        } else {
            Button {
                appState.requestOpenDocument(at: node.url)
            } label: {
                rowLabel(icon: "doc.text", tint: .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(isCurrentFile ? Color.accentColor.opacity(0.2) : Color.clear)
            .contextMenu { contextMenuItems }
        }
    }

    /// Expansion lives in the model so reveals and rescans can drive it.
    private var expansion: Binding<Bool> {
        Binding(
            get: { appState.workspace.expandedURLs.contains(node.url) },
            set: { appState.workspace.setExpanded(node, $0) }
        )
    }

    /// Current expansion state (the folder row's tap toggle reads it).
    private var isExpanded: Bool {
        appState.workspace.expandedURLs.contains(node.url)
    }

    private func rowLabel(icon: String, tint: Color) -> some View {
        Label {
            Text(node.name)
                .foregroundStyle(isCurrentFile ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(tint)
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button("New File") { appState.sidebarNewFile(in: targetFolder) }
        Button("New Folder") { appState.sidebarNewFolder(in: targetFolder) }
        Divider()
        Button("Rename…") { appState.sidebarRename(node) }
        if appState.remoteSync?.contains(node.url) == true {
            Button("Delete from Server…") { appState.sidebarDelete(node) }
                .disabled(node.isFolder)
        } else {
            Button("Move to Trash") { appState.sidebarDelete(node) }
        }
        Divider()
        Button("Reveal in Finder") { appState.sidebarReveal(node) }
    }

    /// Folder ops on a file row target the file's containing folder.
    private var targetFolder: URL {
        node.isFolder ? node.url : node.url.deletingLastPathComponent()
    }
}

/// Sync state under a remote workspace's header: syncing / last synced /
/// error, plus pending uploads and the truncation notice.
private struct RemoteStatusLine: View {
    let sync: RemoteWorkspaceSync

    var body: some View {
        HStack(spacing: 6) {
            switch sync.status {
            case .syncing:
                ProgressView().controlSize(.mini)
                Text("Syncing…")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .lineLimit(2)
                    .help(message)
            case .idle:
                if let lastSynced = sync.lastSynced {
                    Image(systemName: "checkmark.circle")
                    Text("Synced \(lastSynced.formatted(date: .omitted, time: .shortened))")
                } else {
                    Text("Not synced yet")
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        if sync.pendingUploadCount > 0 || sync.isTruncated {
            VStack(alignment: .leading, spacing: 2) {
                if sync.pendingUploadCount > 0 {
                    Text("\(sync.pendingUploadCount) file(s) waiting to upload")
                }
                if sync.isTruncated {
                    Text("Large folder: only its first \(RemoteScripts.maxFiles) files are shown")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }
}
