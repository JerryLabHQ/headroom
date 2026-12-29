import CDisk
import CoreServices
import Foundation

public enum ScanScope: Sendable, Equatable {
    case wholeMac
    case folder(String)

    /// Choosing the startup disk itself means the whole Mac.
    public var normalised: ScanScope {
        if case .folder(let path) = self, ["/", "/System/Volumes/Data"].contains(SafetyPolicy.resolve(path)) { return .wholeMac }
        return self
    }
}

public struct ScanOptions: Sendable, Equatable {
    public var projectIdleDays = 60
    public var largeFileBytes: Int64 = 100_000_000
    public var largeFileIdleDays = 180
    public var downloadIdleDays = 90
    public var temporaryIdleDays = 3
    public var unidentifiedBytes: Int64 = 200_000_000
    public var smallestItem: Int64 = 1_000_000
    public init() {}
}

/// Everything the scan needs to know about this Mac, so tests can supply their own.
public struct ScanEnvironment: Sendable {
    public var home: String
    public var apps: AppIndex
    public var runningApps: Set<String> = []
    public var openFiles: @Sendable () -> OpenFiles = { .none }
    public var lastOpened: @Sendable (String) -> Date? = { _ in nil }
    public var hasFullDiskAccess = true
    public var temporaryFolders: [String] = []
    public var systemFolders: [String] = []
    public var docker: DockerTool?
    public var simulators: SimulatorTool?
    /// Commands this Mac runs on a schedule, beyond the ones in the home folder.
    public var scheduled: @Sendable () -> [String] = { [] }
    public var now = Date()

    public init(home: String, apps: AppIndex) { self.home = home; self.apps = apps }

    public static func live() -> ScanEnvironment {
        let home = SafetyPolicy.resolve(NSHomeDirectory())
        var e = ScanEnvironment(home: home, apps: .installed(home: home))
        e.runningApps = AppIndex.running()
        e.openFiles = { OpenFiles.now() }
        e.lastOpened = { path in
            guard let item = MDItemCreate(nil, path as CFString) else { return nil }
            return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        }
        e.hasFullDiskAccess = FullDiskAccess.isGranted
        let userTemp = SafetyPolicy.resolve(NSTemporaryDirectory())
        e.temporaryFolders = [userTemp, "/private/tmp"]
        e.systemFolders = ["/Applications", "/Library", "/opt", "/usr/local", "/Users/Shared"]
        e.docker = DockerTool.find(home: home)
        e.simulators = SimulatorTool.find()
        e.scheduled = {
            Finisher.jobs(in: ["/Library/LaunchAgents", "/Library/LaunchDaemons"])
                + [Shell.run("/usr/bin/crontab", ["-l"], timeout: 5)?.output ?? ""]
        }
        return e
    }
}

public enum FullDiskAccess {
    /// Reads a file only apps with Full Disk Access can open. macOS doesn't show a prompt for this one.
    public static var isGranted: Bool {
        let fd = open(NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }
}

/// A folder that was measured.
public final class Node: @unchecked Sendable {
    public let name: String
    public private(set) unowned(unsafe) var parent: Node?
    public internal(set) var children: [Node] = []
    public internal(set) var total: Int64 = 0
    public internal(set) var files: Int = 0
    var ownBytes: Int64 = 0
    var exclusive: Int64 = 0
    var newestFile: Int64 = 0       // files directly in this folder
    var newestAnything: Int64 = 0   // this folder and everything below it
    var index: Int32 = 0
    var order: Int32 = 0
    var end: Int32 = 0
    var pending: Int32 = 0
    var isClaimed = false
    var isRepository = false
    var isGitData = false
    var identity = FileIdentity(device: 0, inode: 0)

    init(name: String, parent: Node?) { self.name = name; self.parent = parent }

    public var path: String {
        var parts: [String] = []
        var node: Node? = self
        while let n = node { parts.append(n.name); node = n.parent }
        return parts.reversed().joined(separator: "/")
    }
}

public struct ScanProgress: Sendable {
    public struct Found: Sendable, Identifiable {
        public var id: String { path }
        public var path: String
        public var category: Category
        public var bytes: Int64
    }
    public var bytes: Int64 = 0
    public var files = 0
    public var current = ""
    public var found: [Found] = []
    public var isFinishing = false
    public init() {}
}

public final class ScanResult: @unchecked Sendable {
    public internal(set) var scope: ScanScope = .wholeMac
    public internal(set) var roots: [Node] = []
    public internal(set) var items: [CleanItem] = []
    public internal(set) var unseen: [Unseen] = []
    public internal(set) var ledger = ShareLedger()
    public internal(set) var areas: [(area: DiskArea, bytes: Int64)] = []
    public internal(set) var volume = VolumeSpace(name: "", total: 0, free: 0)
    public internal(set) var snapshots = 0
    public internal(set) var duration: TimeInterval = 0
    public internal(set) var finished = Date()
    public internal(set) var fileCount = 0
    public internal(set) var measured: Int64 = 0
    /// Storage counted more than once in folder sizes because files share it.
    public internal(set) var sharedTwice: Int64 = 0
    public internal(set) var wasStopped = false
    public internal(set) var policy: SafetyPolicy
    init(policy: SafetyPolicy) { self.policy = policy }
}

public enum DiskArea: String, CaseIterable, Sendable, Identifiable {
    case yourFiles, appData, caches, hidden, apps, macOS, notScanned
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .yourFiles: "Your files and projects"
        case .appData: "App data"
        case .caches: "Caches, logs and temporary files"
        case .hidden: "Hidden folders in your home"
        case .apps: "Apps and shared files"
        case .macOS: "macOS"
        case .notScanned: "Not scanned"
        }
    }
}

/// Reads folders on several threads at once. Never writes, never follows links.
public final class Scan: @unchecked Sendable {
    enum Zone: UInt8 { case home, personal, downloads, hidden, library, support, containers, temporary, measured, claimed, git }

    struct Work { var node: Node; var path: String; var zone: Zone; var rule: LocationRule? }

    enum ClaimKind { case location(LocationRule), project(Rules.ProjectRule, lock: String?), browserCache, containerCache, oldDownload, temporary, largeFile, installer }
    struct Claim {
        var kind: ClaimKind
        var path: String
        var node: Node?          // folders
        var parent: Node
        var file: DirectoryEntry? // single files
        var category: Category {
            switch kind {
            case .location(let r): r.category
            case .project: .projects
            case .browserCache, .containerCache: .appCaches
            case .oldDownload, .installer: .downloads
            case .temporary: .temporary
            case .largeFile: .largeFiles
            }
        }
    }

    let scope: ScanScope
    let options: ScanOptions
    let env: ScanEnvironment
    /// The home folder rules are applied to. Usually the real one, but a chosen folder can be an old home.
    let home: String
    let policy: SafetyPolicy
    private let locations: [String: LocationRule]
    private let personalFolders: Set<String>
    private let gated: Set<String>

    // Everything below is guarded by `lock`.
    private let lock = NSCondition()
    private var queue: [Work] = []
    private var active = 0
    private var stopped = false
    private var ended = false
    private var waitingGates: [String: String] = [:]
    private var progressState = ScanProgress()
    private var nodeCount: Int32 = 0
    private var seenLinks: Set<UInt64> = []
    var claims: [Claim] = []
    var shareEntries: [ShareLedger.Entry] = []
    var unseen: [Unseen] = []
    private var lateAccess: (@Sendable (String) -> Void)?

    public init(scope: ScanScope, options: ScanOptions = ScanOptions(), environment: ScanEnvironment) {
        let scope = scope.normalised
        self.scope = scope
        self.options = options
        env = environment
        var home = environment.home
        var chosen: String?
        if case .folder(let path) = scope {
            let path = SafetyPolicy.resolve(path)
            chosen = path
            // A copied or sample home folder gets the same treatment as the real one.
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path + "/Library/Caches", isDirectory: &isDir)
                || FileManager.default.fileExists(atPath: path + "/Library/Application Support", isDirectory: &isDir) { home = path }
        }
        self.home = home
        policy = SafetyPolicy(home: home, chosenFolder: chosen, temporaryFolders: chosen == nil ? environment.temporaryFolders : [])
        locations = Rules.locationTable(home: home)
        personalFolders = Set(SafetyPolicy.personalFolders.map { home + "/" + $0 })
        gated = environment.hasFullDiskAccess || home != environment.home ? []
            : Set(["Desktop", "Documents", "Downloads"].map { home + "/" + $0 })
    }

    public func stop() { lock.lock(); stopped = true; queue.removeAll(); lock.broadcast(); lock.unlock() }

    /// A copy of where things stand. Cheap enough to call many times a second.
    public func progress() -> ScanProgress { lock.lock(); defer { lock.unlock() }; return progressState }

    /// Called if macOS grants access to a folder after the scan had to finish without it.
    public func onLateAccess(_ handler: @escaping @Sendable (String) -> Void) { lock.lock(); lateAccess = handler; lock.unlock() }

    /// Runs the scan. Blocks, so call it from a background thread.
    public func run() -> ScanResult {
        let started = Date()
        let result = ScanResult(policy: policy)
        result.scope = scope

        // Docker and the simulators answer slowly, so ask them while the folders are being read.
        final class Box: @unchecked Sendable { var docker = ToolListing(); var simulators = ToolListing() }
        let box = Box(), tools = DispatchGroup()
        if let docker = env.docker { DispatchQueue.global().async(group: tools) { box.docker = docker.list() } }
        if let simulators = env.simulators { DispatchQueue.global().async(group: tools) { box.simulators = simulators.list() } }

        var roots: [Node] = []
        func addRoot(_ path: String, _ zone: Zone) {
            guard let now = FileIdentity.current(path), now.mode & S_IFMT == S_IFDIR else { return }
            let node = Node(name: path, parent: nil)
            node.identity = now.identity
            node.index = nodeCount; nodeCount += 1
            roots.append(node)
            var rule: LocationRule?
            if let r = locations[path], case .children = r.shape { rule = r }
            queue.append(Work(node: node, path: path, zone: zone, rule: rule))
        }
        switch scope {
        case .wholeMac:
            addRoot(home, .home)
            for folder in env.systemFolders { addRoot(folder, .measured) }
            for folder in env.temporaryFolders { addRoot(folder, .temporary) }
        case .folder(let path):
            let path = SafetyPolicy.resolve(path)
            addRoot(path, zone(forRoot: path))
        }

        let workers = max(4, ProcessInfo.processInfo.activeProcessorCount)
        let group = DispatchGroup()
        for _ in 0..<workers {
            group.enter()
            let thread = Thread { [self] in work(); group.leave() }
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }

        // Wait for the reading to finish. A folder still waiting on a macOS permission prompt gets a
        // short grace period and is then reported as not scanned; the scan never hangs on it.
        lock.lock()
        var graceEnds: Date?
        while !stopped {
            guard queue.isEmpty && active == 0 else { graceEnds = nil; lock.wait(); continue }
            if waitingGates.isEmpty { break }
            let end = graceEnds ?? Date().addingTimeInterval(2)
            graceEnds = end
            if !lock.wait(until: end), queue.isEmpty, active == 0 { break }
        }
        while active > 0 { lock.wait() }
        ended = true
        for (path, name) in waitingGates {
            unseen.append(Unseen(place: name, path: path, reason: .waitingForPermission,
                                 detail: "macOS is asking whether Headroom may look here. Answer the prompt, then scan again."))
        }
        progressState.isFinishing = true
        result.wasStopped = stopped
        lock.broadcast()
        lock.unlock()
        group.wait()

        _ = tools.wait(timeout: .now() + 45)
        Finisher(scan: self, roots: roots, docker: box.docker, simulators: box.simulators).finish(into: result)
        result.duration = Date().timeIntervalSince(started)
        result.finished = Date()
        return result
    }

    private func zone(forRoot path: String) -> Zone {
        if path == home { return .home }
        guard path.hasPrefix(home + "/") else { return .personal }
        let relative = path.dropFirst(home.count + 1)
        if relative.hasPrefix("Library/Application Support") { return .support }
        if relative.hasPrefix("Library/Containers") { return .containers }
        if relative == "Library" || relative.hasPrefix("Library/") { return .library }
        if relative.hasPrefix(".") { return .hidden }
        return relative == "Downloads" ? .downloads : .personal
    }

    // MARK: Reading

    private func work() {
        cd_never_download_placeholders()
        let size = 1 << 18
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        let listing = DirectoryListing()
        while true {
            lock.lock()
            while queue.isEmpty && !ended { lock.wait() }
            guard let next = queue.popLast() else { lock.unlock(); return }
            active += 1
            lock.unlock()

            let error = listing.read(next.path, buffer: buffer, size: size)
            let found = examine(next, listing.entries)
            finish(next, found, error: error)
        }
    }

    private struct Found {
        var work: [Work] = []
        var claims: [Claim] = []
        var shares: [ShareLedger.Entry] = []
        var links: [(UInt64, Int64)] = []
        var unseen: [Unseen] = []
        var gates: [Work] = []
    }

    /// Decides what each entry in a folder is. Runs outside the lock.
    private func examine(_ work: Work, _ entries: [DirectoryEntry]) -> Found {
        var found = Found()
        let node = work.node
        let looksInside = work.zone != .measured && work.zone != .claimed && work.zone != .git
        let isConda = work.zone == .personal && entries.contains { $0.name == "conda-meta" }
        node.isGitData = work.zone == .git

        for e in entries where !e.isDirectory {
            node.files += 1
            if e.name != ".DS_Store", e.isFile { node.newestFile = max(node.newestFile, e.modified) }
            if e.name == ".git" { node.isRepository = true }
            if e.links > 1 {
                found.links.append((e.inode, e.allocated))
                found.shares.append(.init(key: ShareLedger.hardLinkKey(e.inode), bytes: e.allocated, refs: e.links, order: node.index))
            } else {
                node.ownBytes += e.allocated
                node.exclusive += e.privateBytes
                if e.mayShare, e.allocated > e.privateBytes {
                    // A clone that was later edited shares blocks with files we can't name, so it's never
                    // counted as coming back.
                    found.shares.append(.init(key: e.cloneID, bytes: e.allocated - e.privateBytes,
                                              refs: e.cloneRefs > 1 ? e.cloneRefs : .max, order: node.index))
                }
            }
            guard looksInside, e.isFile, !e.failed, !e.isPlaceholder, e.allocated >= options.smallestItem else { continue }
            let path = work.path + "/" + e.name
            if let rule = work.rule, case .children = rule.shape {
                found.claims.append(Claim(kind: .location(rule), path: path, parent: node, file: e))
            } else if work.zone == .temporary {
                found.claims.append(Claim(kind: .temporary, path: path, parent: node, file: e))
            } else if work.zone == .personal || work.zone == .downloads, !isConda {
                let ext = (e.name as NSString).pathExtension.lowercased()
                if work.zone == .downloads, isOldDownload(e) {
                    found.claims.append(Claim(kind: .oldDownload, path: path, parent: node, file: e))
                } else if Rules.installerExtensions.contains(ext) {
                    found.claims.append(Claim(kind: .installer, path: path, parent: node, file: e))
                } else if e.allocated >= options.largeFileBytes {
                    found.claims.append(Claim(kind: .largeFile, path: path, parent: node, file: e))
                }
            }
        }
        node.newestAnything = max(node.newestAnything, node.newestFile)

        for e in entries where e.isDirectory {
            if e.name == ".git" { node.isRepository = true }
            if e.isMountPoint || e.failed { continue }
            let path = work.path + "/" + e.name
            if e.isPlaceholder {
                found.unseen.append(Unseen(place: e.name, path: path, reason: .cloud, detail: "Its contents are in the cloud, not on this Mac."))
                continue
            }
            let child = Node(name: e.name, parent: node)
            child.identity = FileIdentity(device: e.device, inode: e.inode)
            child.newestAnything = e.modified
            var next = Work(node: child, path: path, zone: work.zone, rule: nil)

            if looksInside {
                if personalFolders.contains(path) {
                    guard env.hasFullDiskAccess || home != env.home else {
                        if let u = Self.explainPersonal(path, home: home) { found.unseen.append(u) }
                        continue
                    }
                    next.zone = .measured
                } else if path == home + "/Library/Containers", home == env.home, !env.hasFullDiskAccess {
                    found.unseen.append(Unseen(place: "Data of sandboxed apps", path: path, reason: .needsFullDiskAccess,
                                               detail: "Caches and files that App Store apps and Docker keep in their own containers."))
                    continue
                } else if e.name == "Music" || e.name == "TV", home == env.home, !env.hasFullDiskAccess,
                          path == home + "/Music/Music" || path == home + "/Movies/TV" {
                    // Opening these can make macOS ask about Apple Music, which would hold up the scan for no gain.
                    found.unseen.append(Unseen(place: "\(e.name) library", path: path, reason: .needsFullDiskAccess,
                                               detail: "Measured with Full Disk Access, never offered."))
                    continue
                } else if gated.contains(path) {
                    next.zone = e.name == "Downloads" ? .downloads : .personal
                    found.gates.append(next)
                    continue
                } else if e.name == ".git" {
                    next.zone = .git
                } else if let kind = classify(e, path: path, in: work, entries, isConda: isConda, next: &next) {
                    next.zone = .claimed
                    child.isClaimed = true
                    found.claims.append(Claim(kind: kind, path: path, node: child, parent: node))
                }
            }
            found.work.append(next)
        }
        return found
    }

    /// Returns a claim if this folder is something to offer; otherwise sets how to treat what's inside.
    private func classify(_ e: DirectoryEntry, path: String, in work: Work, _ siblings: [DirectoryEntry],
                          isConda: Bool, next: inout Work) -> ClaimKind? {
        // Reached from a folder above it, a home folder still gets its own rules.
        if path == home { next.zone = .home; return nil }
        if let rule = locations[path] {
            switch rule.shape {
            case .whole: return .location(rule)
            case .children, .grandchildren: next.rule = rule
            case .container: break
            }
            next.zone = path.hasPrefix(home + "/Library/") ? .library : .hidden
            return nil
        }
        if var rule = work.rule {
            if case .grandchildren = rule.shape { rule.shape = .children; next.rule = rule; return nil }
            return .location(rule)
        }
        let ext = (e.name as NSString).pathExtension.lowercased()
        switch work.zone {
        case .home:
            if e.name == "Library" { next.zone = .library }
            else if e.name == "Applications" { next.zone = .measured }
            else if e.name == "Downloads" { next.zone = .downloads }
            else if e.name.hasPrefix(".") { next.zone = .hidden }
            else { next.zone = .personal; return projectClaim(e, path, siblings) }
        case .library:
            if path == home + "/Library/Application Support" { next.zone = .support }
            if path == home + "/Library/Containers" { next.zone = .containers }
        case .containers:
            if path.hasSuffix("/Data/Library/Caches") { return .containerCache }
        case .support:
            if Rules.packageExtensions.contains(ext) { next.zone = .measured; return nil }
            if Rules.browserCaches.contains(e.name) { return .browserCache }
            if e.name == "Cache", siblings.contains(where: { ["Code Cache", "Local Storage", "GPUCache", "Network Persistent State"].contains($0.name) }) {
                return .browserCache
            }
        case .temporary:
            return .temporary
        case .personal, .downloads:
            if Rules.packageExtensions.contains(ext) || isConda { next.zone = .measured; return nil }
            if work.zone == .downloads {
                if isOldDownload(e) { return .oldDownload }
                next.zone = .personal
            }
            return projectClaim(e, path, siblings)
        default: break
        }
        return nil
    }

    private func isOldDownload(_ e: DirectoryEntry) -> Bool {
        let cutoff = Int64(env.now.timeIntervalSince1970) - Int64(options.downloadIdleDays) * 86_400
        return max(e.created, e.modified) < cutoff && !e.name.hasPrefix(".")
    }

    private func projectClaim(_ e: DirectoryEntry, _ path: String, _ siblings: [DirectoryEntry]) -> ClaimKind? {
        guard let rule = Rules.projectByFolder[e.name] else { return nil }
        func has(_ marker: String) -> Bool {
            marker.hasPrefix("*") ? siblings.contains { $0.name.hasSuffix(marker.dropFirst()) }
                                  : siblings.contains { $0.name == marker }
        }
        guard rule.markers.isEmpty || rule.markers.contains(where: has) else { return nil }
        if let inside = rule.inside, access(path + "/" + inside, F_OK) != 0 { return nil }
        return .project(rule, lock: rule.locks.first(where: has))
    }

    /// Records a finished folder and passes completed totals up the tree.
    private func finish(_ work: Work, _ found: Found, error: Int32) {
        lock.lock()
        defer { active -= 1; lock.broadcast(); lock.unlock() }
        let node = work.node
        if error == EPERM || error == EACCES {
            // Folders outside the home that belong to the system aren't worth listing one by one.
            if work.path.hasPrefix(home + "/") { unseen.append(Unseen(place: node.name, path: work.path, reason: .denied, detail: "macOS didn't let the app read this folder.")) }
        }
        for (inode, bytes) in found.links where seenLinks.insert(inode).inserted { node.ownBytes += bytes }
        shareEntries.append(contentsOf: found.shares)
        claims.append(contentsOf: found.claims)
        unseen.append(contentsOf: found.unseen)
        node.total += node.ownBytes
        progressState.bytes += node.ownBytes
        progressState.files += node.files
        if work.zone != .claimed { progressState.current = work.path }
        for claim in found.claims where claim.file != nil && claim.category != .largeFiles && claim.category != .temporary {
            progressState.found.append(.init(path: claim.path, category: claim.category, bytes: claim.file!.allocated))
        }

        node.children = found.work.map(\.node) + found.gates.map(\.node)
        for child in node.children { child.index = nodeCount; nodeCount += 1 }
        node.pending = Int32(found.work.count)
        if stopped { return }
        queue.append(contentsOf: found.work)
        for gate in found.gates { open(gate) }

        var current = node
        while current.pending == 0 {
            if current.isClaimed, let claim = claimCategory(current) {
                progressState.found.append(.init(path: current.path, category: claim, bytes: current.total))
            }
            guard let parent = current.parent else { break }
            parent.total += current.total
            parent.newestAnything = max(parent.newestAnything, current.newestAnything)
            parent.pending -= 1
            current = parent
        }
    }

    private func claimCategory(_ node: Node) -> Category? {
        // Recent claims are near the end, and there are only ever a few hundred.
        guard node.total >= options.smallestItem else { return nil }
        let category = claims.last(where: { $0.node === node })?.category
        return category == .temporary ? nil : category
    }

    /// Looks into a folder macOS may ask about, on its own thread so the prompt can't hold anything up.
    private func open(_ gate: Work) {
        waitingGates[gate.path] = gate.node.name
        Thread.detachNewThread { [self] in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
            defer { buffer.deallocate() }
            let error = DirectoryListing().read(gate.path, buffer: buffer, size: 1 << 16)
            lock.lock()
            defer { lock.broadcast(); lock.unlock() }
            waitingGates[gate.path] = nil
            if error != 0 {
                if !ended {
                    unseen.append(Unseen(place: gate.node.name, path: gate.path, reason: .needsFullDiskAccess,
                                         detail: "Your files in \(gate.node.name)."))
                }
            } else if ended {
                lateAccess?(gate.node.name)
            } else {
                gate.node.parent?.pending += 1
                queue.append(gate)
            }
        }
    }

    private static func explainPersonal(_ path: String, home: String) -> Unseen? {
        let relative = String(path.dropFirst(home.count + 1))
        let known: [String: (String, Unseen.Reason, String)] = [
            "Library/Mail": ("Mail", .personal, "Your messages. Headroom measures them with Full Disk Access but never offers them."),
            "Library/Messages": ("Messages", .personal, "Your conversations. Measured with Full Disk Access, never offered."),
            "Library/Group Containers": ("Files shared between apps", .needsFullDiskAccess, "Data that apps from one developer share."),
            "Library/Mobile Documents": ("iCloud Drive", .cloud, "Deleting something here would delete it from all your devices, so it's never offered."),
            "Library/CloudStorage": ("Cloud drives", .cloud, "Deleting something here would delete it from the cloud too, so it's never offered."),
            ".Trash": ("Trash", .needsFullDiskAccess, "What's in the Trash still takes up space until you empty it."),
        ]
        guard let (place, reason, detail) = known[relative] else { return nil }
        return Unseen(place: place, path: path, reason: reason, detail: detail)
    }
}
