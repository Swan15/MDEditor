import SwiftUI

/// The "Connect to SSH Folder" sheet: pick a server, click through its
/// folders, open one. Logic lives in `RemoteFolderBrowser`.
struct RemoteConnectView: View {
    @State var browser: RemoteFolderBrowser
    let onOpen: (RemoteLocation) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connect to SSH Folder")
                .font(.headline)
            addressBar
            folderList
            footer
        }
        .padding(20)
        .frame(width: 540, height: 460)
        .task {
            if !browser.address.isEmpty { await browser.goToAddress() }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button {
                Task { await browser.goUp() }
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(browser.parent == nil || browser.isLoading)
            .keyboardShortcut(.upArrow, modifiers: .command)
            .help("Enclosing Folder")
            .accessibilityLabel("Enclosing Folder")

            TextField("Location", text: $browser.address, prompt: Text("server:~/folder"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            Button("Go") { Task { await browser.goToAddress() } }
                .keyboardShortcut(browser.isAddressEdited ? .defaultAction : nil)
                .disabled(!browser.isAddressEdited || browser.isLoading)

            Menu("Servers") {
                Section("Servers") {
                    ForEach(browser.hosts, id: \.self) { host in
                        Button(host) { go(RemoteLocation(host: host, path: "~")) }
                    }
                }
                Section("Recent") {
                    ForEach(browser.recents, id: \.self) { recent in
                        Button(recent.displayName) { go(recent) }
                    }
                }
            }
            .fixedSize()
            .disabled(browser.hosts.isEmpty && browser.recents.isEmpty)
        }
    }

    private var folderList: some View {
        List(browser.entries, selection: $browser.selection) { entry in
            Label {
                Text(entry.name).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: entry.isFolder ? "folder.fill" : "doc.text")
                    .foregroundStyle(entry.isFolder ? Color.accentColor : Color.secondary)
            }
        }
        // Double-click: enter a folder, open a file.
        .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { names in
            guard let name = names.first, let entry = browser.entries.first(where: { $0.name == name }) else { return }
            if entry.isFolder {
                Task { await browser.enter(name) }
            } else {
                browser.selection = name
                if let target = browser.target { onOpen(target) }
            }
        }
        .listStyle(.bordered)
        .disabled(browser.isLoading)
        .help("Double-click a folder to look inside")
        .overlay { placeholder }
    }

    @ViewBuilder
    private var placeholder: some View {
        if browser.isLoading {
            ProgressView("Loading…")
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        } else if let message = browser.errorMessage {
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding()
        } else if browser.location == nil {
            Text("Choose a server, or type one and click Go.")
                .foregroundStyle(.secondary)
        } else if browser.entries.isEmpty {
            Text("No subfolders or Markdown files to show")
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Show hidden files", isOn: Binding(
                get: { browser.settings.showHiddenFiles },
                set: { browser.settings.showHiddenFiles = $0 }
            ))
            .help("Show files and folders whose names start with a dot, here and in the sidebar")
            Spacer()
            Button("Cancel", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button {
                if let target = browser.target { onOpen(target) }
            } label: {
                Text(browser.target.map { "Open “\($0.folderName)”" } ?? "Open")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200)
                    .fixedSize()
            }
            .keyboardShortcut(browser.isAddressEdited ? nil : .defaultAction)
            .disabled(browser.target == nil)
        }
    }

    private func go(_ location: RemoteLocation?) {
        guard let location else { return }
        Task { await browser.go(to: location) }
    }
}
