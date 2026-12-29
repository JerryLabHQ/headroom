import CDisk
import Foundation

/// Where trashed things go. The app uses the real Trash; tests can use their own folder.
public protocol Trash: Sendable {
    /// Moves the item and returns where it ended up.
    func accept(_ path: String) throws -> String
}

public struct SystemTrash: Trash {
    public init() {}
    public func accept(_ path: String) throws -> String {
        var result: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &result)
        guard let moved = result?.path else { throw CocoaError(.fileWriteUnknown) }
        return moved
    }
}

public struct CleanOutcome: Identifiable, Sendable {
    public enum Status: Sendable, Equatable {
        case trashed(at: String)
        case deleted
        case putBack
        case skipped(String)
        case failed(String)
    }
    public var item: CleanItem
    public var status: Status
    var identity: FileIdentity?
    public var id: String { item.id }

    public var isInTrash: Bool { if case .trashed = status { true } else { false } }
}

public struct CleanReport: Sendable {
    public var outcomes: [CleanOutcome]
    public var freeBefore: Int64
    public var freeAfter: Int64
    /// What the scan expected to come back once the Trash is emptied.
    public var expected: Int64
    public var volumePath: String
    public var date = Date()

    /// How much more free space there is than before the clean. Other programs also use the disk,
    /// so this can be off by whatever they wrote or deleted in the meantime.
    public var freed: Int64 { freeAfter - freeBefore }
    public var inTrash: [CleanOutcome] { outcomes.filter(\.isInTrash) }
    public var deleted: [CleanOutcome] { outcomes.filter { $0.status == .deleted } }
    public var problems: [CleanOutcome] {
        outcomes.filter { switch $0.status { case .skipped, .failed: true; default: false } }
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

    public init(policy: SafetyPolicy, environment: ScanEnvironment, trash: any Trash = SystemTrash(),
                volumePath: String, runningApps: @escaping @Sendable () -> Set<String>) {
        self.policy = policy
        self.trash = trash
        tools = ToolRunner(docker: environment.docker, simulators: environment.simulators)
        openFiles = environment.openFiles
        self.runningApps = runningApps
        self.volumePath = volumePath
    }

    public func clean(_ items: [CleanItem], ledger: ShareLedger, progress: (CleanOutcome) -> Void = { _ in }) -> CleanReport {
        let before = FreeSpace.now(volumePath)
        let open = openFiles(), running = runningApps()
        let distinct = ShareLedger.withoutNested(items)
        var outcomes: [CleanOutcome] = []
        for item in distinct {
            let outcome = clean(item, open: open, running: running)
            outcomes.append(outcome)
            progress(outcome)
        }
        let done = outcomes.filter { $0.isInTrash || $0.status == .deleted }.map(\.item)
        let after = done.contains { $0.removal.isPermanent } ? FreeSpace.settled(volumePath) : FreeSpace.now(volumePath)
        return CleanReport(outcomes: outcomes, freeBefore: before, freeAfter: after, expected: ledger.frees(done), volumePath: volumePath)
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
                return CleanOutcome(item: item, status: .trashed(at: moved), identity: identity)
            } catch {
                return result(.failed(error.localizedDescription))
            }
        }
    }

    // MARK: After a clean

    /// Deletes, for good, exactly the items this report put in the Trash. Everything else in the Trash is left alone.
    public func emptyFromTrash(_ report: CleanReport) -> CleanReport {
        var report = report
        for i in report.outcomes.indices {
            guard case .trashed(let path) = report.outcomes[i].status else { continue }
            if FileIdentity.isGone(path) { report.outcomes[i].status = Self.afterLeavingTrash(report.outcomes[i]); continue }
            guard FileIdentity.current(path)?.identity == report.outcomes[i].identity else {
                report.outcomes[i].status = .failed("Something else is in its place in the Trash.")
                continue
            }
            do {
                do { try FileManager.default.removeItem(atPath: path) } catch {
                    // Some tools, Go among them, make their folders read-only.
                    Self.makeWritable(path)
                    try FileManager.default.removeItem(atPath: path)
                }
                report.outcomes[i].status = .deleted
            } catch { report.outcomes[i].status = .failed("It's still in the Trash. \(error.localizedDescription)") }
        }
        report.freeAfter = FreeSpace.settled(report.volumePath)
        return report
    }

    /// What became of something that isn't in the Trash any more: put back from Finder, or deleted.
    private static func afterLeavingTrash(_ outcome: CleanOutcome) -> CleanOutcome.Status {
        guard let original = outcome.item.path, let identity = outcome.identity else { return .deleted }
        return FileIdentity.current(original)?.identity == identity ? .putBack : .deleted
    }

    /// Looks again at a finished clean, in case things were put back or the Trash was emptied from Finder since.
    public func refresh(_ report: CleanReport) -> CleanReport {
        var report = report
        for i in report.outcomes.indices {
            if case .trashed(let path) = report.outcomes[i].status, FileIdentity.isGone(path) {
                report.outcomes[i].status = Self.afterLeavingTrash(report.outcomes[i])
            }
        }
        report.freeAfter = FreeSpace.now(report.volumePath)
        return report
    }

    /// Moves everything this report trashed back to where it was.
    public func putBack(_ report: CleanReport) -> CleanReport {
        var report = report
        for i in report.outcomes.indices {
            guard case .trashed(let path) = report.outcomes[i].status, let original = report.outcomes[i].item.path else { continue }
            guard let now = FileIdentity.current(path), now.identity == report.outcomes[i].identity else {
                report.outcomes[i].status = .failed("It's no longer in the Trash.")
                continue
            }
            guard FileIdentity.isGone(original) else {
                report.outcomes[i].status = .failed("There's already something at its old location. It's still in the Trash.")
                continue
            }
            let place = original as NSString
            switch cd_move_back(path, place.deletingLastPathComponent, place.lastPathComponent) {
            case 0: report.outcomes[i].status = .putBack
            case ENOENT: report.outcomes[i].status = .failed("The folder it came from is gone. It's still in the Trash.")
            case ELOOP: report.outcomes[i].status = .failed("The folder it came from now points somewhere else. It's still in the Trash.")
            case let error: report.outcomes[i].status = .failed("It's still in the Trash. \(String(cString: strerror(error))).")
            }
        }
        report.freeAfter = FreeSpace.now(report.volumePath)
        return report
    }

    /// Adds write permission to folders inside `path`, without following links out of it.
    private static func makeWritable(_ path: String) {
        guard let now = FileIdentity.current(path), now.mode & S_IFMT == S_IFDIR else { return }
        chmod(path, now.mode | S_IRWXU)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { makeWritable(path + "/" + name) }
    }
}
