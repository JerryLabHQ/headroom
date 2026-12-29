import CDisk
import Foundation

/// Where trashed things go. The app uses the real Trash; tests can use their own folder.
public protocol Trash: Sendable {
    /// Moves the item and returns where it ended up.
    func accept(_ path: String) throws -> String
    /// Whether `path` is something in this Trash. Nothing else is ever deleted.
    func holds(_ path: String) -> Bool
}

public struct SystemTrash: Trash {
    public init() {}
    public func accept(_ path: String) throws -> String {
        var result: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &result)
        guard let moved = result?.path else { throw CocoaError(.fileWriteUnknown) }
        return moved
    }
    /// Your home folder's Trash, or your own Trash on another disk.
    public func holds(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), parts.count > 3, !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return (path as NSString).deletingLastPathComponent == NSHomeDirectory() + "/.Trash"
            || parts.suffix(3).dropLast() == [".Trashes", "\(getuid())"]
    }
}

public struct CleanOutcome: Identifiable, Sendable, Removed {
    public enum Status: Sendable, Equatable, Codable {
        case trashed(at: String)
        case deleted
        case putBack
        case skipped(String)
        case failed(String)
    }
    public var item: CleanItem
    public var status: Status
    var identity: FileIdentity?
    var lasting: LastingIdentity?
    /// Why the last attempt to put it back or delete it didn't work. It's still in the Trash.
    public var problem: String?
    var isPartlyDeleted = false
    public var id: String { item.id }
    var original: String? { item.path }
    func recognises(_ path: String) -> Bool? {
        guard let now = FileIdentity.current(path) else { return FileIdentity.isGone(path) ? false : nil }
        return now.identity == identity
    }

    public var isInTrash: Bool { if case .trashed = status { true } else { false } }
}

public struct CleanReport: Identifiable, Sendable {
    public var id = UUID()
    public var outcomes: [CleanOutcome]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// What the scan expected to come back once the Trash is emptied.
    public var expected: Int64
    public var volumePath: String
    public var date = Date()
    /// Why this clean isn't in the history, if it couldn't be saved.
    public var historyProblem: String?

    /// How much more free space there is than before the clean. Other programs also use the disk,
    /// so this can be off by whatever they wrote or deleted in the meantime.
    public var freed: Int64 { freeAfter - freeBefore }
    public var inTrash: [CleanOutcome] { outcomes.filter(\.isInTrash) }
    public var deleted: [CleanOutcome] { outcomes.filter { $0.status == .deleted } }
    public var problems: [CleanOutcome] {
        outcomes.filter { switch $0.status { case .skipped, .failed: true; default: $0.problem != nil } }
    }
}

/// Carries out a clean the person has reviewed and confirmed. Checks every item again first.
public struct Cleaner: Sendable {
    let policy: SafetyPolicy
    let trash: any Trash
    let tools: ToolRunner
    let openFiles: @Sendable () -> OpenFiles
    let runningApps: @Sendable () -> Set<String>
    let volumePath: String
    let history: CleanHistory?

    public init(policy: SafetyPolicy, environment: ScanEnvironment, trash: any Trash = SystemTrash(),
                volumePath: String, history: CleanHistory? = nil, runningApps: @escaping @Sendable () -> Set<String>) {
        self.policy = policy
        self.trash = trash
        tools = ToolRunner(docker: environment.docker, simulators: environment.simulators)
        openFiles = environment.openFiles
        self.runningApps = runningApps
        self.volumePath = volumePath
        self.history = history
    }

    public func clean(_ items: [CleanItem], ledger: ShareLedger, progress: (CleanOutcome) -> Void = { _ in }) -> CleanReport {
        let before = FreeSpace.now(volumePath)
        let open = openFiles(), running = runningApps()
        let distinct = ShareLedger.withoutNested(items)
        var report = CleanReport(outcomes: [], freeBefore: before, freeAfter: before, expected: 0, volumePath: volumePath)
        var lastSave = ContinuousClock.now, saveTook = Duration.zero
        for item in distinct {
            let outcome = clean(item, open: open, running: running)
            report.outcomes.append(outcome)
            if outcome.isInTrash || outcome.status == .deleted {
                report.expected += item.frees
                // Save along the way, so a clean that's cut short is still in the history. Each save writes the whole
                // list, so with thousands of items wait a little between them.
                if lastSave.duration(to: .now) >= saveTook * 5 {
                    let start = ContinuousClock.now
                    save(report)
                    lastSave = .now; saveTook = start.duration(to: lastSave)
                }
            }
            progress(outcome)
        }
        let done = report.outcomes.filter { $0.isInTrash || $0.status == .deleted }.map(\.item)
        report.freeAfter = done.contains { $0.removal.isPermanent } ? FreeSpace.settled(volumePath) : FreeSpace.now(volumePath)
        report.expected = ledger.frees(done)
        report.historyProblem = save(report)
        return report
    }

    private func clean(_ item: CleanItem, open: OpenFiles, running: Set<String>) -> CleanOutcome {
        func result(_ status: CleanOutcome.Status) -> CleanOutcome { CleanOutcome(item: item, status: status) }
        switch item.removal {
        case .notOffered(let reason):
            return result(.skipped(reason))
        case .tool(let action):
            if let user = item.inUseBy { return result(.skipped("In use by \(user).")) }
            if let problem = tools.run(action) { return result(.failed(problem)) }
            return result(.deleted)
        case .trash(let identity, _):
            guard let path = item.path else { return result(.failed("Its location is missing.")) }
            if case .refused(let reason) = policy.check(path, expecting: identity) { return result(.skipped(reason)) }
            // An app may have been opened since the scan.
            if let id = item.owner.bundleID?.lowercased(), running.contains(id) { return result(.skipped("\(item.owner.name) is open.")) }
            if let apps = item.usedByApps, running.contains(where: { $0.hasPrefix(apps) }) { return result(.skipped("An app that uses it is open.")) }
            if let user = open.user(of: path) ?? item.project.flatMap(open.user(of:)) { return result(.skipped("In use by \(user).")) }
            if let modified = item.modified, modified != FileIdentity.modified(path) { return result(.skipped("It has changed since the scan.")) }
            do {
                let moved = try trash.accept(path)
                return CleanOutcome(item: item, status: .trashed(at: moved), identity: identity, lasting: LastingIdentity(moved))
            } catch {
                return result(.failed(error.localizedDescription))
            }
        }
    }

    // MARK: After a clean

    /// Deletes, for good, exactly the items this report put in the Trash. Everything else in the Trash is left alone.
    public func emptyFromTrash(_ report: CleanReport) -> CleanReport {
        var report = apply(.deleteForGood, to: report)
        report.freeAfter = FreeSpace.settled(report.volumePath)
        return report
    }

    /// Looks again at a finished clean, in case things were put back or the Trash was emptied from Finder since.
    public func refresh(_ report: CleanReport) -> CleanReport { apply(.look, to: report) }

    /// Moves what this report trashed back to where it was: everything, or only one item.
    public func putBack(_ report: CleanReport, only id: String? = nil) -> CleanReport { apply(.putBack(only: id), to: report) }

    private func apply(_ action: TrashAction, to report: CleanReport) -> CleanReport {
        let original = report
        var report = report
        for i in report.outcomes.indices {
            let before = report
            report.outcomes[i].apply(action, trash: trash) { outcome in
                var now = before
                now.outcomes[i] = outcome
                save(now)
            }
        }
        report.freeAfter = FreeSpace.now(report.volumePath)
        if original.historyProblem != nil || CleanRecord(report) != CleanRecord(original) { report.historyProblem = save(report) }
        return report
    }

    /// Returns why it couldn't be saved, if it couldn't.
    @discardableResult private func save(_ report: CleanReport) -> String? {
        guard let history, let record = CleanRecord(report) else { return nil }
        do { try history.save(record); return nil } catch { return error.localizedDescription }
    }
}
