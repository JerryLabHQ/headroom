import CDisk
import Foundation

/// Decides whether a path may be moved to the Trash. This is the last gate before anything is touched:
/// the cleaner asks it about every item, whatever the interface or the rules said.
public struct SafetyPolicy: Sendable {
    public enum Verdict: Equatable, Sendable {
        case allowed
        case refused(String)
    }

    enum Protection {
        /// The folder, everything in it, and everything that contains it.
        case everything
        /// The folder itself and everything that contains it. Its contents can still be cleaned.
        case folderOnly
    }

    /// Libraries that look like one file in Finder but hold a person's photos, music or video.
    static let libraryExtensions: Set<String> = [
        "photoslibrary", "photolibrary", "aplibrary", "migratedphotolibrary", "musiclibrary", "tvlibrary",
        "imovielibrary", "fcpbundle", "theater", "keychain-db", "keychain",
    ]

    let home: String
    let allowedRoots: [String]
    private let everything: [String]
    private let folderOnly: [String]

    /// - Parameters:
    ///   - home: the home folder whose personal folders are protected.
    ///   - chosenFolder: a folder the person picked to scan, if it isn't the home folder.
    public init(home: String, chosenFolder: String? = nil, temporaryFolders: [String] = []) {
        let home = Self.resolve(home)
        self.home = home
        var roots = [home] + temporaryFolders.map(Self.resolve)
        if let chosenFolder { roots.append(Self.resolve(chosenFolder)) }
        allowedRoots = roots

        // Protect the real home as well when a different folder is being treated as one.
        let homes = Set([home, Self.resolve(NSHomeDirectory())])
        var everything = [
            "/System", "/bin", "/sbin", "/usr", "/dev", "/cores", "/Library", "/Applications", "/opt", "/Network",
            "/private/etc", "/private/var/db", "/private/var/root", "/private/var/vm", "/private/var/protected",
        ]
        var folderOnly = ["/", "/Users", "/Users/Shared", "/Volumes", "/private", "/private/var",
                          "/private/var/folders", "/private/tmp", "/private/var/tmp"]
        for h in homes {
            everything += Self.personalFolders.map { h + "/" + $0 }
            folderOnly += [h] + Self.standardFolders.map { h + "/" + $0 }
        }
        folderOnly += roots
        self.everything = everything.map(Self.fold)
        self.folderOnly = folderOnly.map(Self.fold)
    }

    /// Never deleted, and never offered.
    static let personalFolders = [
        "Library/Keychains", "Library/Mail", "Library/Messages", "Library/Photos", "Library/Calendars",
        "Library/Reminders", "Library/Contacts", "Library/Application Support/AddressBook",
        "Library/Application Support/com.apple.TCC", "Library/Accounts", "Library/Safari", "Library/Cookies",
        "Library/IdentityServices", "Library/HomeKit", "Library/Passes", "Library/Health", "Library/Finance",
        "Library/FinanceBackup", "Library/Mobile Documents", "Library/CloudStorage", "Library/Group Containers",
        "Library/Containers/com.apple.mail", "Library/Containers/com.apple.Notes", "Library/Containers/com.apple.Photos",
        "Library/Containers/com.apple.Safari", "Library/Biome", "Library/Metadata", "Library/Sharing",
        "Library/Application Support/MobileSync", "Library/Application Support/CloudDocs",
        "Library/Application Support/local.headroom.app",  // the history of past cleans
        ".ssh", ".gnupg", ".aws", ".kube", ".azure", ".config/gcloud", ".password-store", ".Trash",
        ".gitconfig", ".zshrc", ".zprofile", ".zshenv", ".bash_profile", ".bashrc", ".profile", ".netrc", ".npmrc",
    ]

    /// The folders macOS expects to exist. What's inside them is judged on its own.
    static let standardFolders = [
        "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications", "Library",
        "Library/Caches", "Library/Logs", "Library/Application Support", "Library/Preferences", "Library/Containers",
        "Library/Developer", "Library/Developer/Xcode", "Library/Developer/CoreSimulator", "Library/LaunchAgents",
        "Library/Saved Application State", "Library/HTTPStorages", "Library/WebKit", "Library/Fonts",
        "Library/Java", "Library/Python", "Library/Android", ".config", ".local", ".local/share", ".cache", ".docker",
    ]

    /// Whether this exact path is off limits, judged on its name alone. Nothing on disk is read.
    public func protection(of path: String) -> String? {
        let p = Self.fold(path)
        for component in p.split(separator: "/") {
            if component == ".git" { return "It's part of a Git repository's history." }
            let ext = (component as Substring).split(separator: ".").last.map(String.init) ?? ""
            if component.contains("."), Self.libraryExtensions.contains(ext) {
                return "It's a photo, music, video or password library."
            }
        }
        for protected in everything {
            if p == protected || p.hasPrefix(protected == "/" ? "/" : protected + "/") {
                return "It's a protected location: \(Format.path(protected))."
            }
            if protected.hasPrefix(p + "/") || p == "/" {
                return "It contains a protected location: \(Format.path(protected))."
            }
        }
        for folder in folderOnly {
            if p == folder { return "It's a standard folder that macOS or your apps expect to find." }
            if folder.hasPrefix(p + "/") { return "It contains a standard folder that macOS expects to find." }
        }
        return nil
    }

    /// An absolute path that names one place, with nothing in it like "..".
    static func isPlain(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("\0") && !path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .contains { $0 == "." || $0 == ".." || $0.isEmpty }
    }

    /// The full check, made immediately before an item is moved.
    public func check(_ path: String, expecting identity: FileIdentity) -> Verdict {
        guard Self.isPlain(path) else { return .refused("Its path isn't valid.") }

        if let reason = protection(of: path) { return .refused(reason) }

        // The folder it's in must be the real folder, not a link that leads somewhere else.
        let parent = (path as NSString).deletingLastPathComponent
        guard let realParent = Self.realPath(parent) else { return .refused("It's no longer there.") }
        let real = realParent == "/" ? "/" + (path as NSString).lastPathComponent
                                     : realParent + "/" + (path as NSString).lastPathComponent
        guard Self.fold(real) == Self.fold(path) else {
            return .refused("It's reached through a link to another folder.")
        }
        guard allowedRoots.contains(where: { Self.fold(real).hasPrefix(Self.fold($0) + "/") }) else {
            return .refused("It's outside the folders that were scanned.")
        }
        guard let now = FileIdentity.current(path) else { return .refused("It's no longer there.") }
        guard now.mode & S_IFMT != S_IFLNK else { return .refused("It's a link to something else, not the thing itself.") }
        guard now.identity == identity else {
            return .refused("It was replaced by something else after the scan.")
        }
        return now.mode & S_IFMT == S_IFDIR ? checkContents(of: path) : .allowed
    }

    /// Looks through a folder for things that must never go with it. Doesn't follow links, and refuses the
    /// folder if any part of it can't be looked at.
    func checkContents(of folder: String) -> Verdict {
        var pending = [folder]
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 17, alignment: 16)
        defer { buffer.deallocate() }
        while let next = pending.popLast() {
            let listing = DirectoryListing()
            let error = listing.read(next, buffer: buffer, size: 1 << 17)
            // A folder that has just gone has nothing left in it to protect.
            guard error == 0 || error == ENOENT else { return .refused("Part of it couldn't be checked: \(Format.path(next)).") }
            for entry in listing.entries {
                if entry.failed { return .refused("Part of it couldn't be checked: \(Format.path(next)).") }
                if entry.isMountPoint { return .refused("Another disk is connected inside it: \(Format.path(next + "/" + entry.name)).") }
                if entry.isDirectory || entry.name.hasSuffix("-db") || entry.name.hasSuffix(".keychain") {
                    let ext = (entry.name as NSString).pathExtension.lowercased()
                    if Self.libraryExtensions.contains(ext) {
                        return .refused("It contains a photo, music, video or password library: \(Format.path(next + "/" + entry.name)).")
                    }
                }
                if entry.isDirectory, !entry.isPlaceholder { pending.append(next + "/" + entry.name) }
            }
        }
        return .allowed
    }

    // Mac file systems normally ignore case, so protection has to as well.
    static func fold(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }

    static func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }
    static func resolve(_ path: String) -> String { realPath(path) ?? path }
}

/// A folder that's held open, so what was checked and what's worked on are the same folder, even if another program
/// puts something else in its place.
public final class OpenFolder {
    public let descriptor: Int32
    /// Where it really is, whatever name it was opened by.
    let path: String

    private init(descriptor: Int32, path: String) { self.descriptor = descriptor; self.path = path }
    deinit { close(descriptor) }

    public static func open(_ path: String) -> Result<OpenFolder, POSIXError> {
        let descriptor = cd_open_folder(path)
        guard descriptor >= 0 else { return .failure(POSIXError(.init(rawValue: -descriptor) ?? .EIO)) }
        var real = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &real) == 0 else { close(descriptor); return .failure(POSIXError(.EIO)) }
        return .success(OpenFolder(descriptor: descriptor, path: String(cString: real)))
    }

    /// Whether it's at `path`, and not only reached by it.
    func isReally(at path: String) -> Bool { SafetyPolicy.fold(self.path) == SafetyPolicy.fold(path) }
}
