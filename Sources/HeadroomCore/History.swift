import CDisk
import Foundation

/// Recognises something later on, even after a restart. macOS numbers disks afresh every time it starts, so
/// the device number in `FileIdentity` is only good until then. A disk's own identifier never changes, and
/// APFS never gives a file's number to another file.
public struct LastingIdentity: Codable, Hashable, Sendable {
    var volume: String
    var inode: UInt64

    init(volume: String, inode: UInt64) { self.volume = volume; self.inode = inode }

    /// Nil if nothing is there, or the disk has no identifier.
    init?(_ path: String) {
        guard let now = FileIdentity.current(path), let volume = Self.volume(of: path) else { return nil }
        self.init(volume: volume, inode: now.identity.inode)
    }

    static func volume(of path: String) -> String? {
        try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    /// Whether the disk that holds, or held, `path` is connected.
    func isConnected(at path: String) -> Bool {
        var place = path
        while place != "/", FileIdentity.isGone(place) { place = (place as NSString).deletingLastPathComponent }
        return Self.volume(of: place) == volume
    }
}

/// What can be done with things a clean put in the Trash.
public enum TrashAction: Sendable, Equatable {
    /// See what's become of them: the Trash may have been emptied, or things put back, from Finder.
    case look
    /// All of them, or only the one with this identifier.
    case putBack(only: String?)
    case deleteForGood
}

/// One thing a clean removed. This session's report and the saved history share the code that puts it back.
protocol Removed {
    var id: String { get }
    var status: CleanOutcome.Status { get set }
    var problem: String? { get set }
    var isPartlyDeleted: Bool { get set }
    var original: String? { get }
    var lasting: LastingIdentity? { get }
    /// Whether this is what's at `path` now, or nil if there's no telling.
    func recognises(_ path: String) -> Bool?
}

extension Removed {
    /// - Parameter beforeDeleting: called with `isPartlyDeleted` set, just before a folder is deleted, so that can
    ///   be saved. If the app is stopped halfway, what's left of the folder must never be passed off as the original.
    mutating func apply(_ action: TrashAction, trash: any Trash, beforeDeleting: (Self) -> Void = { _ in }) {
        if case .putBack(let only?) = action, only != id { return }
        look()
        guard problem == nil, case .trashed(let path) = status else { return }
        if action == .look { return }
        let place = path as NSString, folder = place.deletingLastPathComponent
        guard case .success(let open) = OpenFolder.open(folder), open.isReally(at: folder), trash.holds(path) else {
            problem = "It isn't in the Trash, so it was left alone."
            return
        }
        // Recognised once more now that the folder is held open.
        guard let now = FileIdentity.current(path), recognises(path) == true else {
            problem = "It changed just now, so it was left alone."
            return
        }
        switch action {
        case .look: break
        case .putBack: putBack(place.lastPathComponent, from: open)
        case .deleteForGood: delete(place.lastPathComponent, now, in: open, beforeDeleting: beforeDeleting)
        }
    }

    private mutating func look() {
        guard case .trashed(let path) = status else { return }
        problem = nil
        if FileIdentity.isGone(path) {
            // A connected disk always has the folder its Trash is in.
            guard !FileIdentity.isGone((path as NSString).deletingLastPathComponent), lasting?.isConnected(at: path) ?? true else {
                problem = "The disk it's on isn't connected."
                return
            }
        } else {
            guard let same = recognises(path) else {
                problem = "Headroom can't be sure this is still the same item, so it won't touch it. You can drag it out of the Trash yourself."
                return
            }
            if same { return }
            // Something else has taken its name in the Trash since, so it must have left.
        }
        status = original.flatMap(recognises) == true ? .putBack : .deleted
    }

    private mutating func putBack(_ name: String, from trash: OpenFolder) {
        guard !isPartlyDeleted else { problem = "Part of it has already been deleted, so it can't be put back."; return }
        guard let original, SafetyPolicy.isPlain(original) else {
            problem = "Its old location isn't valid. It's still in the Trash."
            return
        }
        guard FileIdentity.isGone(original) else {
            problem = "There's already something at its old location. It's still in the Trash."
            return
        }
        let place = original as NSString, folder: OpenFolder
        switch OpenFolder.open(place.deletingLastPathComponent) {
        case .success(let open): folder = open
        case .failure(let error): problem = Self.explain(error.code.rawValue); return
        }
        // A clean never takes anything from a protected location, so nothing can belong there. A path can also name a
        // folder in disguise, such as by its number, so this goes by where the folder really is.
        guard folder.isReally(at: place.deletingLastPathComponent),
              SafetyPolicy(home: NSHomeDirectory()).protection(of: original) == nil else {
            problem = "Headroom doesn't put things in a protected location. It's still in the Trash."
            return
        }
        let error = cd_move_back(trash.descriptor, name, folder.descriptor, place.lastPathComponent)
        if error == 0 { status = .putBack } else { problem = Self.explain(error) }
    }

    private static func explain(_ error: Int32) -> String {
        switch error {
        case ENOENT: "The folder it came from is gone. It's still in the Trash."
        case ELOOP: "The folder it came from now points somewhere else. It's still in the Trash."
        default: "It's still in the Trash. \(String(cString: strerror(error)))."
        }
    }

    private mutating func delete(_ name: String, _ now: (identity: FileIdentity, mode: mode_t), in trash: OpenFolder, beforeDeleting: (Self) -> Void) {
        let wasPartlyDeleted = isPartlyDeleted
        if now.mode & S_IFMT == S_IFDIR {
            isPartlyDeleted = true
            beforeDeleting(self)
        }
        var deleted: Int64 = 0
        let error = cd_delete(trash.descriptor, name, now.identity.device, now.identity.inode, &deleted)
        if error == 0 { status = .deleted; return }
        // If nothing went, it's still whole.
        if deleted == 0 { isPartlyDeleted = wasPartlyDeleted }
        problem = "It couldn't be deleted\(deleted == 0 ? "" : " completely"). \(String(cString: strerror(error)))."
    }
}

/// One finished clean, as it's kept on disk.
public struct CleanRecord: Codable, Identifiable, Sendable, Equatable {
    public struct Entry: Codable, Identifiable, Sendable, Equatable, Removed {
        public var id: String
        public var name: String
        /// Where it was, or nil for things inside Docker.
        public var path: String?
        /// Space it took up, counted the way du counts it.
        public var onDisk: Int64
        /// Space it was expected to give back on its own. Less than `onDisk` if copies elsewhere share its storage.
        public var frees: Int64
        public var status: CleanOutcome.Status
        public var isPartlyDeleted = false
        var categoryName: String
        var lasting: LastingIdentity?
        /// Why the last attempt to do something with it didn't work. Not saved: it may not be true next time.
        public var problem: String?

        private enum CodingKeys: String, CodingKey { case id, name, path, onDisk, frees, status, isPartlyDeleted, categoryName = "category", lasting }

        public var category: Category? { Category(rawValue: categoryName) }
        public var isInTrash: Bool { if case .trashed = status { true } else { false } }
        public var canBePutBack: Bool { isInTrash && !isPartlyDeleted }
        var original: String? { path }
        func recognises(_ path: String) -> Bool? {
            guard let lasting, let now = LastingIdentity(path) else { return FileIdentity.isGone(path) ? false : nil }
            return now == lasting
        }
    }

    /// Goes up if the format changes in a way older versions would misread.
    static let currentVersion = 1
    var version = CleanRecord.currentVersion
    public var id: UUID
    public var date: Date
    /// Space everything in this clean was expected to give back together. Copies can share storage, so this can be
    /// more than the items' own figures added up.
    public var expected: Int64
    public var entries: [Entry]

    /// Nil if the clean removed nothing.
    public init?(_ report: CleanReport) {
        entries = report.outcomes.compactMap { outcome in
            switch outcome.status {
            case .skipped, .failed: return nil
            case .trashed, .deleted, .putBack:
                return Entry(id: outcome.id, name: outcome.item.name, path: outcome.item.path, onDisk: outcome.item.onDisk, frees: outcome.item.frees, status: outcome.status,
                             isPartlyDeleted: outcome.isPartlyDeleted, categoryName: outcome.item.category.rawValue, lasting: outcome.lasting, problem: outcome.problem)
            }
        }
        guard !entries.isEmpty else { return nil }
        id = report.id; date = report.date; expected = report.expected
    }

    public var inTrash: [Entry] { entries.filter(\.isInTrash) }
    public var deleted: [Entry] { entries.filter { $0.status == .deleted } }
    public var restored: [Entry] { entries.filter { $0.status == .putBack } }

    /// What some of the entries give back together.
    public func space(_ some: [Entry]) -> Int64 {
        some.count == entries.count ? expected : min(expected, some.reduce(0) { $0 + $1.frees })
    }

    /// Whether `space` can be too low: some of these may share storage with each other, which their own figures leave out.
    public func isAtLeast(_ some: [Entry]) -> Bool {
        some.count > 1 && some.count < entries.count && CleanItem.sharesStorage(onDisk: expected, frees: entries.reduce(0) { $0 + $1.frees })
    }
}

/// The list of past cleans. Each is a small file of its own, so a damaged one can't take the others with it.
public struct CleanHistory: Sendable {
    public let folder: String
    let trash: any Trash

    public init(folder: String, trash: any Trash = SystemTrash()) { self.folder = folder; self.trash = trash }

    public static func standardFolder(_ app: String) -> String { NSHomeDirectory() + "/Library/Application Support/\(app)/History" }

    private func file(_ id: UUID) -> String { folder + "/\(id.uuidString).json" }
    /// Only files this class made. Anything else in the folder is ignored, and never deleted.
    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".json") && UUID(uuidString: String($0.dropLast(5))) != nil }.map { folder + "/" + $0 }
    }

    /// Newest first, with how many couldn't be read.
    public func load() -> (records: [CleanRecord], unreadable: Int) {
        struct Version: Decodable { var version: Int }
        let decoder = JSONDecoder(), files = files
        let records = files.compactMap { file -> CleanRecord? in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
                  let version = try? decoder.decode(Version.self, from: data).version, version <= CleanRecord.currentVersion,
                  let record = try? decoder.decode(CleanRecord.self, from: data), self.file(record.id) == file else { return nil }
            return record
        }
        return (records.sorted { $0.date > $1.date }, files.count - records.count)
    }

    public func save(_ record: CleanRecord) throws {
        // The names of someone's folders are nobody else's business.
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(record).write(to: URL(fileURLWithPath: file(record.id)), options: .atomic)
    }

    /// Forgets every clean. The things they removed aren't touched.
    public func clear() throws {
        for file in files { try FileManager.default.removeItem(atPath: file) }
    }

    /// Does something with what a saved clean left in the Trash, and saves the outcome.
    public func apply(_ action: TrashAction, to record: CleanRecord) -> CleanRecord {
        let original = record
        var record = record
        for i in record.entries.indices {
            // While this entry is being worked on `record` still holds its old state, so save a copy with the new one.
            let before = record
            record.entries[i].apply(action, trash: trash) { entry in
                var now = before
                now.entries[i] = entry
                try? save(now)
            }
        }
        if record != original { try? save(record) }
        return record
    }
}
