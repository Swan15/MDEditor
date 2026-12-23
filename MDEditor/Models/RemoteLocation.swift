import Foundation

/// A folder on an SSH host: `host` is anything `ssh` accepts as a
/// destination (an alias from `~/.ssh/config` such as `myserver`, or
/// `user@host`), `path` is the remote folder (`~`, `~/notes`,
/// `/srv/docs`; a relative path is relative to the remote home).
///
/// Written and parsed as `host:path` (scp style), e.g. `myserver:~/notes`.
struct RemoteLocation: Codable, Hashable, Sendable {
    let host: String
    let path: String

    /// Validates both parts; nil when the host could be mistaken for an ssh
    /// option or holds characters no destination needs.
    init?(host: String, path: String) {
        let host = host.trimmingCharacters(in: .whitespaces)
        var path = path.trimmingCharacters(in: .whitespaces)
        guard Self.isValidHost(host) else { return nil }
        if path.isEmpty { path = "~" }
        // An absolute path pasted after the suggested `host:~` or `host:~/`.
        if path.hasPrefix("~//") { path = String(path.dropFirst(2)) }
        // Trailing slashes carry no meaning ("~/notes/" == "~/notes").
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard !path.contains("\n"), !path.contains("\0") else { return nil }
        self.host = host
        self.path = path
    }

    /// Parses `host:path`; a bare `host` means its home folder.
    init?(parsing text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = text.firstIndex(of: ":") else {
            self.init(host: text, path: "~")
            return
        }
        self.init(host: String(text[..<colon]), path: String(text[text.index(after: colon)...]))
    }

    private enum CodingKeys: String, CodingKey { case host, path }

    /// Decoding re-validates (stored sessions are untrusted input too).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let location = RemoteLocation(
            host: try container.decode(String.self, forKey: .host),
            path: try container.decode(String.self, forKey: .path)
        ) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid remote location"))
        }
        self = location
    }

    /// `host:path`, the form shown in the UI and stored in recents.
    var displayName: String { "\(host):\(path)" }

    /// Last path component for compact titles (`~` stays `~`).
    var folderName: String {
        guard path != "~", path != "/" else { return path }
        return (path as NSString).lastPathComponent
    }

    /// Letters, digits and `@ . _ -` (no leading `-`, so it can never be
    /// read as an ssh option).
    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 255, !host.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@._-")
        return host.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// The local mirror folder for this location under `base`
    /// (`base/<host>/<path slug>`); stable across launches.
    func mirrorDirectory(base: URL) -> URL {
        base.appendingPathComponent(Self.slug(host), isDirectory: true)
            .appendingPathComponent(Self.slug(path), isDirectory: true)
    }

    /// File-name-safe form of `text` (anything outside `A-Z a-z 0-9 . _ -`
    /// becomes `_`; `~` reads as `home`).
    static func slug(_ text: String) -> String {
        var text = text
        if text == "~" { text = "home" } else if text.hasPrefix("~/") { text = "home/" + text.dropFirst(2) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let mapped = String(text.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty || trimmed == "." || trimmed == ".." ? "root" : trimmed
    }
}

/// Size + modification time of a remote file: the change detector (the
/// mirror re-downloads a file only when its stamp moved).
struct RemoteFileStamp: Codable, Equatable, Sendable {
    var size: Int64
    var mtime: Int64
}

/// One level of each requested folder, as listed by `RemoteScripts.manifest`.
struct RemoteManifest: Equatable, Sendable {
    /// The folder's absolute path on the host.
    var root: String
    /// Relative path (no leading `./`) → stamp.
    var files: [String: RemoteFileStamp]
    /// True when the listing hit `RemoteScripts.maxFiles` and was cut short.
    var truncated: Bool
    /// Folders that were actually listed ("" is the root). Absence can only
    /// be concluded for entries directly inside one of these.
    var listed: Set<String> = [""]
    /// Subfolders found in the listed folders.
    var folders: Set<String> = []

    /// Parent folder of a relative path ("" for top-level entries).
    static func parent(of relative: String) -> String {
        (relative as NSString).deletingLastPathComponent
    }

    /// Parses the manifest script's output: a `ROOT<TAB>path` line, then per
    /// listed folder a `LIST<TAB>./path` line, `DIR<TAB>./path` lines and
    /// `size:mtime:./relative/path` file lines. Malformed lines and paths
    /// that could escape the mirror are skipped.
    static func parse(_ output: String) -> RemoteManifest? {
        var root: String?
        var files: [String: RemoteFileStamp] = [:]
        var listed: Set<String> = []
        var folders: Set<String> = []
        var counts: [String: Int] = [:]
        var truncated = false
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.hasPrefix("ROOT\t") {
                root = String(line.dropFirst(5))
                continue
            }
            if line.hasPrefix("LIST\t") {
                let name = String(line.dropFirst(5))
                if name == "." { listed.insert("") } else if let folder = RemoteScripts.relativePath(fromListing: name) { listed.insert(folder) }
                continue
            }
            if line.hasPrefix("DIR\t") {
                if let folder = RemoteScripts.relativePath(fromListing: String(line.dropFirst(4))) { folders.insert(folder) }
                continue
            }
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let size = Int64(parts[0]),
                  let mtime = Int64(parts[1].split(separator: ".").first ?? ""),
                  let relative = RemoteScripts.relativePath(fromListing: String(parts[2])) else { continue }
            let count = counts[parent(of: relative), default: 0] + 1
            counts[parent(of: relative)] = count
            guard count <= RemoteScripts.maxFiles else { truncated = true; continue }
            files[relative] = RemoteFileStamp(size: size, mtime: mtime)
        }
        guard let root else { return nil }
        return RemoteManifest(root: root, files: files, truncated: truncated, listed: listed, folders: folders)
    }
}

/// The POSIX `sh` scripts run on the host (via `ssh host sh -c '…'`).
/// Portable across GNU (Linux) and BSD (macOS) userlands: `stat` flavor is
/// detected at run time, `tar -T -` reads names from stdin on both.
enum RemoteScripts {
    /// Listing cap per folder; a bigger one is mirrored partially (flagged
    /// in the UI).
    static let maxFiles = 5000

    /// Files above this size are skipped (KiB, `find -size` units).
    static let maxFileKiB = 4096

    /// Exit status when the folder can't be entered.
    static let folderNotFoundStatus: Int32 = 41

    /// Single-quotes `text` for `sh` (`'` becomes `'\''`).
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `cd` into the location's folder, `~` expanding to the remote home.
    static func cd(_ path: String) -> String {
        let enter: String
        if path == "~" {
            enter = "cd"
        } else if path.hasPrefix("~/") {
            enter = "cd \"$HOME\"/" + quote(String(path.dropFirst(2)))
        } else {
            enter = "cd -- " + quote(path)
        }
        return "\(enter) 2>/dev/null || exit \(folderNotFoundStatus)"
    }

    /// Picks `stat` arguments printing `size:mtime:name` (GNU vs BSD).
    private static let statSelector =
        "if stat -c %s . >/dev/null 2>&1; then S='stat -c %s:%Y:%n'; else S='stat -f %z:%m:%N'; fi"

    /// Lists ONE level of every folder named on stdin (`.` or `./a/b`, one
    /// per line): subfolders and Markdown files, without `.git` and
    /// dependency folders. Hidden entries are always listed and filtered in
    /// the UI: were they left out, a sync would delete their local copies. Never recursive — a home folder can hold tens of
    /// thousands of files. Folders that are gone or unreadable get no
    /// `LIST` line. Symlinked folders count as folders (`-H` enters them).
    static func manifest(path: String) -> String {
        """
        \(cd(path))
        printf 'ROOT\\t%s\\n' "$(pwd -P)"
        \(statSelector)
        while IFS= read -r d; do
        [ -d "$d" ] && [ -r "$d" ] && [ -x "$d" ] || continue
        printf 'LIST\\t%s\\n' "$d"
        find -H "$d" -mindepth 1 -maxdepth 1 ! -name .git ! -name node_modules ! -name __pycache__ ! -name site-packages \
        \\( -type d -o -type l \\) -exec sh -c 'for p do [ -d "$p" ] && printf "DIR\\t%s\\n" "$p"; done' sh {} + </dev/null 2>/dev/null
        find -H "$d" -mindepth 1 -maxdepth 1 ! -name '.mdeditor-upload-*' -type f \\( -iname '*.md' -o -iname '*.markdown' \\) \
        -size -\(maxFileKiB)k -exec $S {} + </dev/null 2>/dev/null | head -n \(maxFiles + 1)
        done
        exit 0
        """
    }

    /// Finds what a typed path means: prints `DIR<TAB>folder` or
    /// `FILE<TAB>folder<TAB>name`, the folder as `~/…` when it is under the
    /// home. A home-relative path that doesn't exist is retried from `/`
    /// (`~/home/ubuntu/x` pasted for `/home/ubuntu/x`).
    static func resolve(path: String) -> String {
        let relative = path == "~" ? "" : path.hasPrefix("~/") ? String(path.dropFirst(2)) : path
        return """
        r=\(quote(relative))
        case "$r" in /*) p=$r ;; '') p=$HOME ;; *) p=$HOME/$r; [ -e "$p" ] || p=/$r ;; esac
        if [ -d "$p" ]; then d=$p; n=
        elif [ -f "$p" ]; then d=$(dirname -- "$p"); n=$(basename -- "$p")
        else exit \(folderNotFoundStatus); fi
        cd -- "$d" 2>/dev/null || exit \(folderNotFoundStatus)
        d=$(pwd)
        case "$d" in "$HOME") d='~' ;; "$HOME"/*) d="~/${d#"$HOME"/}" ;; esac
        if [ -n "$n" ]; then printf 'FILE\\t%s\\t%s\\n' "$d" "$n"; else printf 'DIR\\t%s\\n' "$d"; fi
        """
    }

    /// Streams a tar of the files named on stdin (one `./path` per line).
    /// Files that vanished since the listing are skipped, not fatal.
    static func download(path: String) -> String {
        """
        \(cd(path))
        tar -cf - -T - 2>/dev/null
        exit 0
        """
    }

    /// Writes stdin to `relative` (creating parent folders) via a temp file
    /// + rename, then prints the new `size:mtime:./path` stamp line.
    static func upload(path: String, relative: String) -> String {
        let target = "./" + relative
        let parent = (target as NSString).deletingLastPathComponent
        let temp = parent + "/.mdeditor-upload-" + (relative as NSString).lastPathComponent
        return """
        \(cd(path))
        \(statSelector)
        mkdir -p -- \(quote(parent)) && cat > \(quote(temp)) && mv -f -- \(quote(temp)) \(quote(target)) && $S \(quote(target))
        """
    }

    /// Renames `from` to `to` (both relative); fails when `to` exists.
    static func rename(path: String, from: String, to: String) -> String {
        """
        \(cd(path))
        [ -e \(quote("./" + to)) ] && { echo 'An item with that name already exists.' >&2; exit 1; }
        mv -- \(quote("./" + from)) \(quote("./" + to))
        """
    }

    /// Deletes one file (never folders — the mirror only shows Markdown,
    /// so a folder may hold things the user can't see).
    static func deleteFile(path: String, relative: String) -> String {
        """
        \(cd(path))
        [ -d \(quote("./" + relative)) ] && { echo 'Refusing to delete a folder.' >&2; exit 1; }
        rm -f -- \(quote("./" + relative))
        """
    }

    /// `./a/b.md` → `a/b.md`; nil for anything that isn't a plain relative
    /// path inside the folder (`..`, empty or `.` components).
    static func relativePath(fromListing name: String) -> String? {
        guard name.hasPrefix("./") else { return nil }
        let relative = String(name.dropFirst(2))
        return isSafeRelativePath(relative) ? relative : nil
    }

    /// True for `a/b.md`-style paths that stay inside the folder.
    static func isSafeRelativePath(_ relative: String) -> Bool {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\n"), !relative.contains("\0") else { return false }
        return relative.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Parses one `size:mtime:./path` stamp line (upload's output).
    static func stamp(fromLine line: String) -> RemoteFileStamp? {
        RemoteManifest.parse("ROOT\t/\n" + line)?.files.values.first
    }
}

/// What the mirror remembers between syncs (persisted next to it).
struct RemoteSyncState: Codable, Equatable, Sendable {
    /// Stamp of every file as last downloaded / uploaded.
    var known: [String: RemoteFileStamp] = [:]
    /// Files saved locally whose upload hasn't succeeded yet (local wins:
    /// they're re-uploaded on the next sync instead of being overwritten).
    var pendingUploads: Set<String> = []
    /// Folders seen on the server (a local folder missing here is the
    /// user's own new one and is never removed by a sync).
    var knownFolders: Set<String> = []

    init() {}

    /// `knownFolders` is absent in state files written before folders
    /// loaded on demand.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        known = try container.decode([String: RemoteFileStamp].self, forKey: .known)
        pendingUploads = try container.decode(Set<String>.self, forKey: .pendingUploads)
        if let folders = try container.decodeIfPresent(Set<String>.self, forKey: .knownFolders) {
            knownFolders = folders
        } else {
            // Every folder above a downloaded file came from the server.
            for file in known.keys {
                var folder = RemoteManifest.parent(of: file)
                while !folder.isEmpty, knownFolders.insert(folder).inserted {
                    folder = RemoteManifest.parent(of: folder)
                }
            }
        }
    }
}

/// One sync round's work, decided from the manifest and the saved state.
struct RemoteSyncPlan: Equatable {
    var downloads: [String] = []
    var localDeletions: [String] = []
    var uploads: [String] = []
    /// Folders gone from the server (topmost only; their contents go too).
    var folderDeletions: [String] = []

    var isEmpty: Bool { downloads.isEmpty && localDeletions.isEmpty && uploads.isEmpty && folderDeletions.isEmpty }

    /// Pure planning:
    /// - pending uploads always go up (the user's saved edit wins);
    /// - `protected` files (open with unsaved edits) are left alone;
    /// - a remote file downloads when new, changed, or missing locally;
    /// - a file or folder that vanished from a listed folder is removed from
    ///   the mirror, unless it holds a pending or protected file.
    static func make(
        manifest: RemoteManifest,
        state: RemoteSyncState,
        localExists: (String) -> Bool,
        protected: Set<String> = []
    ) -> RemoteSyncPlan {
        var plan = RemoteSyncPlan()
        for (relative, stamp) in manifest.files {
            if state.pendingUploads.contains(relative) || protected.contains(relative) { continue }
            if state.known[relative] != stamp || !localExists(relative) {
                plan.downloads.append(relative)
            }
        }
        // A truncated listing can't prove absence: never delete from it.
        if !manifest.truncated {
            for relative in state.known.keys
            where manifest.files[relative] == nil && manifest.listed.contains(RemoteManifest.parent(of: relative)) {
                if state.pendingUploads.contains(relative) || protected.contains(relative) { continue }
                plan.localDeletions.append(relative)
            }
        }
        // The folder list has no cap, so it does prove absence.
        let kept = state.pendingUploads.union(protected)
        for folder in state.knownFolders
        where !manifest.folders.contains(folder) && manifest.listed.contains(RemoteManifest.parent(of: folder)) {
            if kept.contains(where: { $0.hasPrefix(folder + "/") }) { continue }
            plan.folderDeletions.append(folder)
        }
        plan.folderDeletions.sort()
        plan.uploads = Array(state.pendingUploads)
        plan.downloads.sort()
        plan.localDeletions.sort()
        plan.uploads.sort()
        return plan
    }
}

/// `Host` aliases from an OpenSSH client config (wildcards skipped), for
/// the connect dialog's suggestions.
enum SSHConfigHosts {
    static func parse(_ config: String) -> [String] {
        var seen: Set<String> = []
        var hosts: [String] = []
        for rawLine in config.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#") else { continue }
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard words.count >= 2, words[0].lowercased() == "host" else { continue }
            for alias in words.dropFirst() where !alias.contains("*") && !alias.contains("?") && !alias.hasPrefix("!") {
                if RemoteLocation.isValidHost(alias), seen.insert(alias).inserted {
                    hosts.append(alias)
                }
            }
        }
        return hosts
    }
}
