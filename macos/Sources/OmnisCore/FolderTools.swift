import Foundation
import PDFKit

/// The one folder the user has picked for OMNIS to work in.
///
/// Everything is held inside that folder: a path is followed through any links and refused if it
/// ends up outside. Files that usually hold secrets are never read. Reading is done at once;
/// making a file and moving one are previews the user confirms. Nothing is deleted or written over.
public final class FolderTools: AssistantTools, @unchecked Sendable {
    public static let folderKey = "OMNISFilesFolder"
    public let service = "files"
    public let toolNames: Set<String> = ["files_list", "files_find", "files_read", "files_create", "files_move"]
    /// What is in a file may have been written by anyone.
    public let deliversOthersWords = true
    /// Only a file's own words. A list of names is not treated the same way.
    public func deliversOthersWords(for tool: String) -> Bool { tool == "files_read" }
    private let root: @Sendable () -> URL?
    private let files = FileManager.default

    static let mostListed = 200
    static let mostFound = 40
    static let mostCharacters = 20_000
    static let mostBytes = 8_000_000
    static let mostNewCharacters = 50_000

    public init(root: @escaping @Sendable () -> URL? = FolderTools.chosenFolder) {
        self.root = root
    }

    public static let chosenFolder: @Sendable () -> URL? = {
        guard let path = UserDefaults.standard.string(forKey: folderKey), path.hasPrefix("/") else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return tooWide(url) ? nil : url
    }

    /// True for a folder that holds far more than a working folder should: the whole disk, the home folder, or a system folder.
    public static func tooWide(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        if path == "/" || path == home || path == home + "/Library" || path.hasPrefix(home + "/Library/") { return true }
        if home.hasPrefix(path + "/") { return true }
        return ["/System", "/Library", "/Applications", "/private", "/usr", "/bin", "/sbin", "/etc", "/var", "/Volumes"].contains { path == $0 || path.hasPrefix($0 + "/") }
            && !path.hasPrefix("/private/var/folders/") && !path.hasPrefix("/Volumes/")
    }

    /// Names that usually hold passwords or keys. Never read, listed only by name.
    static func looksSecret(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let parts = url.pathComponents.map { $0.lowercased() }
        if parts.contains(where: { [".ssh", ".aws", ".gnupg", ".docker", ".git"].contains($0) }) { return true }
        if name == ".env" || name.hasPrefix(".env.") || name == ".envrc" || name == ".netrc" || name == ".npmrc" || name == ".pypirc"
            || name == ".git-credentials" || name == ".htpasswd" || name.hasPrefix("id_rsa") || name.hasPrefix("id_ed25519")
            || name.hasPrefix("credentials") || name.hasPrefix("secrets.") || name.hasPrefix("service-account") || name == "kubeconfig"
            || name.hasPrefix("terraform.tfstate") { return true }
        return ["pem", "key", "p12", "pfx", "p8", "jks", "ppk", "gpg", "kdbx", "keystore", "tfvars"].contains(url.pathExtension.lowercased())
    }

    /// The place a path given by a model points to, or nil if it would leave the folder.
    /// `mustExist` is false for a file about to be made: then its folder must exist and be inside.
    func place(_ given: String, in root: URL, mustExist: Bool = true) -> URL? {
        let tidy = given.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tidy.count <= 400, !tidy.contains("\0") else { return nil }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        var relative = tidy
        if relative.hasPrefix(base.path + "/") { relative = String(relative.dropFirst(base.path.count + 1)) }
        else if relative == base.path || relative == "." || relative == "/" { relative = "" }
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~") else { return nil }
        let wanted = relative.isEmpty ? base : base.appendingPathComponent(relative).standardizedFileURL
        // Links are followed before the check, so a link inside cannot lead outside.
        let real = mustExist ? wanted.resolvingSymlinksInPath() : wanted.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(wanted.lastPathComponent)
        guard real.path == base.path || real.path.hasPrefix(base.path + "/") else { return nil }
        if mustExist, !files.fileExists(atPath: real.path) { return nil }
        // Nothing hidden: names that begin with a dot hold settings, keys and the workings of other tools.
        guard !real.path.dropFirst(base.path.count).split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        return real
    }

    func shown(_ url: URL, in root: URL) -> String {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.path
        return path == base ? "." : String(path.dropFirst(base.count + 1))
    }

    private func folder() throws -> URL {
        guard let root = root() else {
            throw ToolRefusal("no folder has been picked for OMNIS. Tell the user to choose one with \"Choose folder\" in the dashboard's System panel")
        }
        return root
    }

    /// The words in a file: plain text, or the text of a PDF. Nil for anything else.
    static func text(of url: URL) -> String? {
        if url.pathExtension.lowercased() == "pdf" {
            guard let document = PDFDocument(url: url) else { return nil }
            var text = ""
            for index in 0..<min(document.pageCount, 60) {
                text += (document.page(at: index)?.string ?? "") + "\n"
                if text.count > mostCharacters { break }
            }
            return text
        }
        guard let data = try? Data(contentsOf: url), !data.prefix(4_096).contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        let root = try folder()
        switch tool {
        case "files_list":
            guard let place = place(arguments["folder"] ?? "", in: root) else { throw ToolRefusal("there is no such folder inside the user's folder") }
            guard let names = try? files.contentsOfDirectory(at: place, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                             options: [.skipsHiddenFiles]) else { throw ToolRefusal("that is not a folder that can be listed") }
            let lines = names.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.prefix(Self.mostListed).map { url -> String in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let kind = values?.isDirectory == true ? "folder" : ByteCountFormatter.string(fromByteCount: Int64(values?.fileSize ?? 0), countStyle: .file)
                return "\(CalendarFormatter.clean(shown(url, in: root))) | \(kind)"
            }
            let more = names.count > Self.mostListed ? "\n(\(names.count - Self.mostListed) more not shown.)" : ""
            return .read(content: ToolArguments.fenced("What is in \(shown(place, in: root)) in the user's folder. Names only.",
                                                       (lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")) + more), note: "Listed your folder")
        case "files_find":
            let wanted = CalendarFormatter.clean(arguments["name"] ?? "").lowercased()
            guard wanted.count >= 2 else { throw ToolRefusal("say a few letters of the file's name to look for") }
            let base = root.resolvingSymlinksInPath()
            var found: [String] = []
            var looked = 0
            if let walker = files.enumerator(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                while let url = walker.nextObject() as? URL {
                    looked += 1
                    if looked > 20_000 || found.count >= Self.mostFound { break }
                    if url.lastPathComponent.lowercased().contains(wanted) { found.append(CalendarFormatter.clean(shown(url, in: root))) }
                }
            }
            return .read(content: ToolArguments.fenced("Files in the user's folder whose name contains \"\(wanted)\".",
                                                       found.isEmpty ? "(none found)" : found.joined(separator: "\n")), note: "Searched your folder")
        case "files_read":
            guard let place = place(arguments["file"] ?? "", in: root) else { throw ToolRefusal("there is no such file inside the user's folder. Use files_list or files_find first") }
            guard !Self.looksSecret(place) else { throw ToolRefusal("that file usually holds passwords or keys, and OMNIS does not read those") }
            guard (try? place.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw ToolRefusal("that is not an ordinary file") }
            let size = (try? place.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= Self.mostBytes else { throw ToolRefusal("that file is too large to read") }
            guard let text = Self.text(of: place) else { throw ToolRefusal("that is not a text or PDF file, so it cannot be read here") }
            let cut = String(text.prefix(Self.mostCharacters))
            let note = text.count > cut.count ? "\n(Only the first part is shown: the file is longer.)" : ""
            return .read(content: ToolArguments.fenced("The file \(CalendarFormatter.clean(shown(place, in: root))) from the user's folder.", cut) + note,
                         note: "Read 1 file")
        case "files_create":
            let text = arguments["text"] ?? ""
            guard let place = place(arguments["file"] ?? "", in: root, mustExist: false), !place.hasDirectoryPath, !place.lastPathComponent.hasPrefix(".") else {
                throw ToolRefusal("say where inside the user's folder the new file goes, with its name")
            }
            guard !files.fileExists(atPath: place.path) else { throw ToolRefusal("a file with that name is already there, and OMNIS does not write over files. Pick another name") }
            // The vault's OMNIS folder holds what OMNIS remembers; only OMNIS's own code writes there.
            guard !Vault.isOwnPlace(place) else { throw ToolRefusal("that folder belongs to OMNIS's memory, and files are not made in it") }
            guard files.fileExists(atPath: place.deletingLastPathComponent().path) else { throw ToolRefusal("the folder for that file does not exist") }
            guard !Self.looksSecret(place), !text.isEmpty, text.count <= Self.mostNewCharacters else { throw ToolRefusal("that file cannot be made: it needs some text, not too long, and an ordinary name") }
            let name = shown(place, in: root)
            return .proposal(ActionProposal(service: service, kind: "create_file", heading: "New file", title: name,
                                            rows: [ChangeRow("Size", "\(text.count) characters"), ChangeRow("Says", NotesTools.preview(text))],
                                            confirmLabel: "Create file", payload: ["action": "create", "file": name, "text": text]))
        case "files_move":
            guard let from = place(arguments["from"] ?? "", in: root), from.path != root.resolvingSymlinksInPath().path,
                  let to = place(arguments["to"] ?? "", in: root, mustExist: false) else {
                throw ToolRefusal("say which file inside the user's folder to move, and where inside it to put it")
            }
            guard (try? from.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw ToolRefusal("only single files are moved, not folders") }
            guard !Self.looksSecret(from), !Self.looksSecret(to) else { throw ToolRefusal("files that usually hold passwords or keys are not moved, and nothing is given such a name") }
            guard !files.fileExists(atPath: to.path) else { throw ToolRefusal("something is already at that place, and OMNIS does not write over files") }
            guard !Vault.isOwnPlace(to), !Vault.isOwnPlace(from) else { throw ToolRefusal("that folder belongs to OMNIS's memory, and files are not moved in or out of it") }
            guard files.fileExists(atPath: to.deletingLastPathComponent().path) else { throw ToolRefusal("the folder to move it into does not exist") }
            return .proposal(ActionProposal(service: service, kind: "move_file", heading: "Move file", title: shown(from, in: root),
                                            rows: [ChangeRow("To", shown(to, in: root))], confirmLabel: "Move",
                                            payload: ["action": "move", "from": shown(from, in: root), "to": shown(to, in: root)]))
        default:
            throw ToolRefusal("that is not something OMNIS can do with files")
        }
    }

    /// Everything is checked again here: the folder may have changed since the preview was shown.
    public func perform(_ proposal: ActionProposal) async throws -> String {
        let root = try folder()
        switch proposal.payload["action"] {
        case "create":
            guard let place = place(proposal.payload["file"] ?? "", in: root, mustExist: false), let text = proposal.payload["text"],
                  !files.fileExists(atPath: place.path), !Self.looksSecret(place) else { throw ToolRefusal("that file can no longer be made there") }
            // Fails rather than replaces if something appeared there in the meantime.
            do { try Data(text.utf8).write(to: place, options: .withoutOverwriting) } catch { throw ToolRefusal("the file could not be made: something is already there") }
            return "Created \(shown(place, in: root))"
        case "move":
            guard let from = place(proposal.payload["from"] ?? "", in: root), let to = place(proposal.payload["to"] ?? "", in: root, mustExist: false),
                  !files.fileExists(atPath: to.path), !Self.looksSecret(from), !Self.looksSecret(to),
                  (try? from.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { throw ToolRefusal("that can no longer be moved there") }
            try files.moveItem(at: from, to: to)
            return "Moved to \(shown(to, in: root))"
        default:
            throw ToolRefusal("there is nothing to do")
        }
    }
}
