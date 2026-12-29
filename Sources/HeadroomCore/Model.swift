import Foundation

/// The lists shown in the sidebar.
public enum Category: String, CaseIterable, Codable, Sendable, Identifiable {
    case projects, packages, toolchains, xcode, docker
    case appCaches, logs, temporary, leftovers
    case downloads, largeFiles, unidentified

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .projects: "Project files"
        case .packages: "Package downloads"
        case .toolchains: "Installed versions"
        case .xcode: "Xcode and simulators"
        case .docker: "Docker"
        case .appCaches: "App caches"
        case .logs: "Logs and reports"
        case .temporary: "Temporary files"
        case .leftovers: "Removed apps"
        case .downloads: "Old downloads"
        case .largeFiles: "Large files"
        case .unidentified: "Other large folders"
        }
    }

    public var summary: String {
        switch self {
        case .projects: "Dependencies and build output inside your projects. Your own code is never listed."
        case .packages: "Copies that Homebrew, npm, pip and other package managers keep to avoid downloading twice."
        case .toolchains: "Language versions and SDKs added by tools such as nvm, SDKMAN and rustup."
        case .xcode: "Build data, archives and simulated devices."
        case .docker: "Images, volumes and build cache. Docker deletes these permanently; they can't go to the Trash."
        case .appCaches: "Files apps keep so they load faster. Apps make them again when they need them."
        case .logs: "Diagnostic records. Nothing depends on them, but old entries can't be recreated."
        case .temporary: "Files in the system's temporary folders that nothing has touched for several days."
        case .leftovers: "Files that belong to apps no longer on this Mac."
        case .downloads: "Things that have sat in Downloads for months, and installers anywhere in your folders."
        case .largeFiles: "Big files in your own folders that haven't been opened for a long time."
        case .unidentified: "Large folders that aren't clearly safe to delete. Look inside before you choose."
        }
    }
}

/// What it costs to delete something.
public enum Consequence: String, Codable, Sendable {
    case rebuilt, download, gone, unknown

    public var title: String {
        switch self {
        case .rebuilt: "Rebuilt automatically"
        case .download: "Needs downloading again"
        case .gone: "Gone for good"
        case .unknown: "Can't tell"
        }
    }

    public var isReplaceable: Bool { self == .rebuilt || self == .download }
}

public struct Owner: Hashable, Sendable {
    public enum Kind: Sendable { case app, project, tool, macOS, unknown }
    public var name: String
    public var kind: Kind
    public var bundleID: String?

    public init(_ name: String, _ kind: Kind, bundleID: String? = nil) {
        self.name = name; self.kind = kind; self.bundleID = bundleID
    }
    public static let unknown = Owner("Can't tell", .unknown)
}

/// When something was last used, and how we know.
public struct LastUsed: Hashable, Sendable {
    public enum Basis: Sendable {
        case opened, projectChanged, written
        /// macOS has no record of use. `date` is then only when the file last changed.
        case notRecorded
    }
    public var date: Date?
    public var basis: Basis
    public init(_ date: Date?, _ basis: Basis) { self.date = date; self.basis = basis }

    public var label: String {
        switch basis {
        case .opened: "Last opened"
        case .projectChanged: "Project last changed or built"
        case .written: "Last written to"
        case .notRecorded: "Last changed; use isn't recorded"
        }
    }
}

/// Pins an item to the exact file system object that was scanned.
public struct FileIdentity: Hashable, Sendable {
    public var device: Int32
    public var inode: UInt64
    public init(device: Int32, inode: UInt64) { self.device = device; self.inode = inode }

    /// Whether nothing is there. A folder macOS won't let us look at doesn't count as empty.
    static func isGone(_ path: String) -> Bool {
        var s = stat()
        return lstat(path, &s) != 0 && errno == ENOENT
    }

    /// When the file at `path` last changed, in whole seconds.
    static func modified(_ path: String) -> Int64? {
        var s = stat()
        return lstat(path, &s) == 0 ? Int64(s.st_mtimespec.tv_sec) : nil
    }

    /// The identity of whatever is at `path` now, without following a link.
    public static func current(_ path: String) -> (identity: FileIdentity, mode: mode_t)? {
        var s = stat()
        guard lstat(path, &s) == 0 else { return nil }
        return (FileIdentity(device: s.st_dev, inode: UInt64(s.st_ino)), s.st_mode)
    }
}

/// Things only their own tool can delete. There is no undo for any of them.
public enum ToolCommand: Hashable, Sendable {
    case dockerImage(references: [String])
    case dockerVolume(String)
    case dockerBuildCache
    case simulatorDevice(String)
    case simulatorRuntime(String)
}

public enum Removal: Hashable, Sendable {
    case trash(FileIdentity, isDirectory: Bool)
    case tool(ToolCommand)
    /// Shown so the space is explained, but not offered for deletion.
    case notOffered(String)

    public var isPermanent: Bool { if case .tool = self { true } else { false } }
}

public struct CleanItem: Identifiable, Hashable, Sendable {
    public var id: String
    public var category: Category
    public var name: String
    /// Absolute path, or nil for things inside Docker.
    public var path: String?
    public var what: String
    public var owner: Owner
    public var lastUsed: LastUsed
    public var consequence: Consequence
    public var consequenceDetail: String
    /// Space the item occupies, counted the way du counts it.
    public var onDisk: Int64
    /// Space that comes back if this item alone is deleted.
    public var frees: Int64
    public var removal: Removal
    public var inUseBy: String?
    /// Selected by default. Only ever true for things that can be rebuilt or downloaded again.
    public var suggested: Bool
    /// Why the item isn't selected by default.
    public var note: String?
    /// For a single file, when it had last changed at the time of the scan.
    var modified: Int64?
    /// The project it belongs to. Someone working anywhere in the project counts as using the item.
    var project: String?
    /// The start of the bundle identifiers of the apps that use it, if there are several.
    var usedByApps: String?
    /// This item's entries in the scan's `ShareLedger`.
    var exclusive: Int64
    var shares: Range<Int>

    public var isSelectable: Bool {
        if case .notOffered = removal { return false }
        return inUseBy == nil
    }
    /// Some of the item's storage is shared with files outside it.
    public var sharesStorage: Bool { Self.sharesStorage(onDisk: onDisk, frees: frees) }
    public static func sharesStorage(onDisk: Int64, frees: Int64) -> Bool { onDisk - frees > max(1_000_000, onDisk / 100) }

    public init(id: String, category: Category, name: String, path: String?, what: String, owner: Owner,
                lastUsed: LastUsed, consequence: Consequence, consequenceDetail: String,
                onDisk: Int64, frees: Int64, removal: Removal, inUseBy: String? = nil,
                suggested: Bool = false, note: String? = nil) {
        self.id = id; self.category = category; self.name = name; self.path = path; self.what = what
        self.owner = owner; self.lastUsed = lastUsed; self.consequence = consequence
        self.consequenceDetail = consequenceDetail; self.onDisk = onDisk; self.frees = frees
        self.removal = removal; self.inUseBy = inUseBy; self.suggested = suggested; self.note = note
        self.exclusive = frees; self.shares = 0..<0
    }
}

/// Somewhere the scan couldn't look, or chose not to.
public struct Unseen: Hashable, Sendable, Identifiable {
    public enum Reason: Sendable { case needsFullDiskAccess, waitingForPermission, denied, personal, cloud, toolUnavailable }
    public var place: String
    public var path: String?
    public var reason: Reason
    public var detail: String
    public var id: String { place + (path ?? "") }
    public init(place: String, path: String?, reason: Reason, detail: String) {
        self.place = place; self.path = path; self.reason = reason; self.detail = detail
    }
}

/// Records which storage is shared between files, so that the space a *set* of items frees can be
/// worked out. APFS clones and hard links only give space back once the last copy goes.
public struct ShareLedger: Sendable {
    struct Entry: Sendable {
        var key: UInt64      // clone id, or inode with the top bit set for hard links
        var bytes: Int64     // shared bytes that come back when every copy is gone
        var refs: UInt32     // copies that exist on the volume
        var order: Int32     // position of the owning folder in the tree
    }
    var entries: [Entry] = []

    static func hardLinkKey(_ inode: UInt64) -> UInt64 { inode | (1 << 63) }

    /// Shared bytes released when every entry in `ranges` is deleted together.
    func released(_ ranges: [Range<Int>]) -> Int64 {
        var seen: [UInt64: (count: UInt32, bytes: Int64, refs: UInt32)] = [:]
        for range in ranges {
            for e in entries[range] {
                if let s = seen[e.key] {
                    seen[e.key] = (s.count + 1, max(s.bytes, e.bytes), max(s.refs, e.refs))
                } else {
                    seen[e.key] = (1, e.bytes, e.refs)
                }
            }
        }
        return seen.values.reduce(0) { $1.count >= $1.refs ? $0 + $1.bytes : $0 }
    }

    /// Total space `items` give back together. Items inside other items are counted once.
    public func frees(_ items: [CleanItem]) -> Int64 {
        let distinct = Self.withoutNested(items)
        return distinct.reduce(0) { $0 + $1.exclusive } + released(distinct.map(\.shares))
    }

    /// Drops items that sit inside another item in the list.
    public static func withoutNested(_ items: [CleanItem]) -> [CleanItem] {
        let folders = Set(items.compactMap(\.path))
        guard folders.count > 1 else { return items }
        return items.filter { item in
            guard var path = item.path else { return true }
            while let slash = path.lastIndex(of: "/"), slash != path.startIndex {
                path = String(path[..<slash])
                if folders.contains(path) { return false }
            }
            return true
        }
    }
}

public struct VolumeSpace: Sendable, Equatable {
    public var name: String
    public var total: Int64
    public var free: Int64
    public var used: Int64 { total - free }

    public init(name: String, total: Int64, free: Int64) { self.name = name; self.total = total; self.free = free }

    public static func at(_ path: String) -> VolumeSpace {
        let url = URL(fileURLWithPath: path)
        let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeLocalizedNameKey])
        return VolumeSpace(name: v?.volumeLocalizedName ?? "Disk",
                           total: Int64(v?.volumeTotalCapacity ?? 0), free: FreeSpace.now(path))
    }
}

public enum Format {
    public static func bytes(_ n: Int64) -> String {
        if n <= 0 { return "0 KB" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = n < 1_000_000 ? [.useKB] : [.useMB, .useGB, .useTB]
        return f.string(fromByteCount: n)
    }
    /// "~/dev/app" instead of "/Users/me/dev/app".
    public static func path(_ path: String, home: String = NSHomeDirectory()) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
    public static func age(_ date: Date, now: Date = Date()) -> String {
        let days = Int(now.timeIntervalSince(date) / 86_400)
        switch days {
        case ..<1: return "Today"
        case 1: return "Yesterday"
        case 2..<60: return "\(days) days ago"
        case 60..<700: return "\(days / 30) months ago"
        default: return "\((days + 30) / 365) years ago"
        }
    }
    public static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : many ?? one + "s")"
    }
}
