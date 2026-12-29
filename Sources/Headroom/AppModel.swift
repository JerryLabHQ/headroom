import AppKit
import HeadroomCore
import Observation
import SwiftUI

enum Page: Hashable {
    case overview, folders, unseen, history
    case category(HeadroomCore.Category)
}

/// Everything the windows show. Scanning and cleaning happen off the main thread; only results arrive here.
@MainActor @Observable
final class AppModel {
    /// There's one window and one scan at a time. Views read this directly instead of through the environment,
    /// because table cells can lose their environment while rows are being removed, and that stops the app.
    static let shared = AppModel()

    enum Phase { case welcome, scanning, ready }
    enum ReviewStage { case reviewing, cleaning(done: Int, of: Int), finished }

    private(set) var phase = Phase.welcome
    private(set) var progress = ScanProgress()
    private(set) var result: ScanResult?
    private(set) var itemsByCategory: [HeadroomCore.Category: [CleanItem]] = [:]
    /// Space each list would free if everything in it that can be selected was.
    private(set) var listed: [HeadroomCore.Category: Int64] = [:]
    /// Space each list frees with the current selection.
    private(set) var selectedByCategory: [HeadroomCore.Category: Int64] = [:]
    private(set) var selectedTotal: Int64 = 0
    var selection: Set<CleanItem.ID> = [] { didSet { if selection != oldValue { addUpSelection() } } }
    var page: Page? = .overview
    var showsInspector = true
    var highlighted: CleanItem.ID?

    var isReviewing = false
    private(set) var stage = ReviewStage.reviewing
    private(set) var report: CleanReport?
    /// Past cleans, newest first, including this session's.
    private(set) var records: [CleanRecord] = []
    /// Saved cleans that are damaged, or were written by a newer version.
    private(set) var unreadableRecords = 0
    /// The clean whose things are being put back or deleted at the moment.
    private(set) var workingOn: CleanRecord.ID?
    var isWorkingInTrash: Bool { workingOn != nil }
    /// Free space measured after the last change made here. Nil until something changes.
    private(set) var freeNow: Int64?
    private(set) var hasFullDiskAccess = FullDiskAccess.isGranted
    /// A folder macOS granted access to after the scan had finished without it.
    private(set) var newlyAllowed: String?

    var options = ScanOptions.saved { didSet { options.save() } }

    private var scan: Scan?
    private var environment: ScanEnvironment?
    private var itemsByID: [CleanItem.ID: CleanItem] = [:]
    private var adding: Task<Void, Never>?
    private var trashWork: Task<Void, Never>?
    private let history = CleanHistory(folder: AppModel.historyFolder)
    /// Set when checking the interface against real files, so that nothing can be cleaned.
    var isReadOnly = false
    var adjustEnvironment: (inout ScanEnvironment) -> Void = { _ in }

    // MARK: Scanning

    func startScan(_ scope: ScanScope = .wholeMac) {
        guard !isReviewing else { return }  // the review sheet works on the current results
        let scope = scope.normalised
        scan?.stop()
        phase = .scanning
        progress = ScanProgress()
        result = nil; report = nil; newlyAllowed = nil; freeNow = nil
        selection = []; itemsByCategory = [:]; listed = [:]; itemsByID = [:]; highlighted = nil
        page = .overview
        hasFullDiskAccess = FullDiskAccess.isGranted
        let options = options, adjust = adjustEnvironment

        Task {
            var environment = await Task.detached(priority: .userInitiated) { ScanEnvironment.live() }.value
            if case .folder = scope { environment.docker = nil; environment.simulators = nil }
            adjust(&environment)
            let scan = Scan(scope: scope, options: options, environment: environment)
            self.scan = scan
            self.environment = environment
            scan.onLateAccess { folder in Task { @MainActor in self.newlyAllowed = folder } }
            let ticker = Task {
                while !Task.isCancelled {
                    progress = scan.progress()
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            let result = await Task.detached(priority: .userInitiated) { scan.run() }.value
            ticker.cancel()
            guard self.scan === scan else { return }  // a newer scan took over
            finish(result)
        }
    }

    func stopScan() { scan?.stop() }

    private func finish(_ result: ScanResult) {
        self.result = result
        progress = scan?.progress() ?? progress
        itemsByID = Dictionary(result.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        itemsByCategory = Dictionary(grouping: result.items, by: \.category)
        phase = .ready
        let groups = itemsByCategory
        Task {
            listed = await Task.detached { groups.mapValues { result.ledger.frees($0.filter(\.isSelectable)) } }.value
        }
        selection = Set(result.items.filter(\.suggested).map(\.id))
    }

    var scopeTitle: String {
        if case .folder(let path) = result?.scope { return Format.path(path) }
        return "This Mac"
    }

    // MARK: Selecting

    func item(_ id: CleanItem.ID?) -> CleanItem? { id.flatMap { itemsByID[$0] } }
    var selectedItems: [CleanItem] { selection.compactMap { itemsByID[$0] }.sorted { ($0.frees, $1.id) > ($1.frees, $0.id) } }
    var suggestedIDs: Set<CleanItem.ID> { Set((result?.items ?? []).filter(\.suggested).map(\.id)) }

    func toggle(_ item: CleanItem) {
        guard item.isSelectable else { return }
        if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
    }
    func resetSelection(in category: HeadroomCore.Category? = nil, to suggested: Bool) {
        let scope = (result?.items ?? []).filter { category == nil || $0.category == category }
        var new = selection.subtracting(scope.map(\.id))
        if suggested { new.formUnion(scope.filter(\.suggested).map(\.id)) }
        selection = new
    }

    /// Copies can share storage, so a total isn't a sum. Working it out can take a moment with many files.
    private func addUpSelection() {
        adding?.cancel()
        guard let ledger = result?.ledger else { selectedTotal = 0; selectedByCategory = [:]; return }
        let items = selection.compactMap { itemsByID[$0] }
        adding = Task {
            let (total, groups) = await Task.detached(priority: .userInitiated) {
                (ledger.frees(items), Dictionary(grouping: items, by: \.category).mapValues(ledger.frees))
            }.value
            if !Task.isCancelled { selectedTotal = total; selectedByCategory = groups }
        }
    }

    // MARK: Cleaning

    func startReview() {
        guard phase == .ready, !selection.isEmpty else { return }
        stage = .reviewing
        isReviewing = true
    }

    private var cleaner: Cleaner? { cleaner(saving: true) }
    private func cleaner(saving: Bool) -> Cleaner? {
        guard let result, let environment else { return nil }
        return Cleaner(policy: result.policy, environment: environment, volumePath: root, history: saving ? history : nil,
                       runningApps: { AppIndex.running() })
    }
    private var root: String {
        if case .folder(let path) = result?.scope { path } else { environment?.home ?? NSHomeDirectory() }
    }

    /// Only called from the button in the review sheet.
    func clean(_ items: [CleanItem]) {
        guard !isReadOnly, case .reviewing = stage, let cleaner, let result, !items.isEmpty else { return }
        stage = .cleaning(done: 0, of: items.count)
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                var done = 0
                return cleaner.clean(items, ledger: result.ledger) { _ in
                    done += 1
                    let now = done
                    Task { @MainActor in if case .cleaning = self.stage { self.stage = .cleaning(done: now, of: items.count) } }
                }
            }.value
            self.report = report
            freeNow = report.freeAfter
            if let record = CleanRecord(report) { records.insert(record, at: 0) }
            stage = .finished
            forget(report.outcomes.filter { $0.isInTrash || $0.status == .deleted }.map(\.item))
            // Something that turned out not to be safe shouldn't stay ticked for the next clean.
            selection.subtract(report.problems.map(\.item.id))
        }
    }

    /// Takes cleaned items out of the lists.
    private func forget(_ gone: [CleanItem]) {
        let paths = Set(gone.compactMap(\.path)), ids = Set(gone.map(\.id))
        for category in itemsByCategory.keys {
            itemsByCategory[category]?.removeAll { item in
                ids.contains(item.id) || (item.path.map { p in paths.contains { p.hasPrefix($0 + "/") } } ?? false)
            }
        }
        let left = itemsByCategory.values.flatMap { $0 }
        itemsByID = Dictionary(left.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        selection = selection.intersection(itemsByID.keys)
        if itemsByID[highlighted ?? ""] == nil, case .category(let category) = page { highlighted = itemsByCategory[category]?.first?.id }
        addUpLists()
    }

    private func addUpLists() {
        guard let result else { return }
        let groups = itemsByCategory
        Task { listed = await Task.detached { groups.mapValues { result.ledger.frees($0.filter(\.isSelectable)) } }.value }
    }

    /// Space held by things from the last clean that are still in the Trash.
    var waitingInTrash: Int64 {
        guard let result, let report else { return 0 }
        return result.ledger.frees(report.inTrash.map(\.item))
    }

    // MARK: The Trash and past cleans

    func deleteForGood(_ id: CleanRecord.ID) { workInTrash(.deleteForGood, on: [id]) }
    func putBack(_ id: CleanRecord.ID, only entry: CleanRecord.Entry.ID? = nil) { workInTrash(.putBack(only: entry), on: [id]) }

    /// Cleans other than this session's last one that still have things in the Trash.
    var earlierInTrash: [CleanRecord] { records.filter { $0.id != report?.id && !$0.inTrash.isEmpty } }

    func loadHistory() {
        Task {
            let history = history
            let (saved, unreadable) = await Task.detached { history.load() }.value
            let known = Set(records.map(\.id))
            records = (records + saved.filter { !known.contains($0.id) }).sorted { $0.date > $1.date }
            unreadableRecords = unreadable
            checkTrash()
        }
    }

    /// Forgets the list of cleans. Whatever they left in the Trash stays there.
    func clearHistory() {
        let history = history, previous = trashWork
        trashWork = Task {
            await previous?.value
            do { try await Task.detached { try history.clear() }.value; records = []; unreadableRecords = 0 } catch { loadHistory() }
        }
    }

    private func checkTrash() {
        let waiting = Set(records.filter { !$0.inTrash.isEmpty }.map(\.id))
        if !waiting.isEmpty { workInTrash(.look, on: waiting) }
    }

    private static var historyFolder: String {
        #if DRIVER
        if let folder = ProcessInfo.processInfo.environment["HEADROOM_HISTORY"] { return folder }
        #endif
        return CleanHistory.standardFolder(Bundle.main.bundleIdentifier ?? "local.headroom.app")
    }

    /// Puts restored items back in the lists, whether they were restored here or from Finder.
    private func relistRestored() {
        let restored = report?.outcomes.filter { $0.status == .putBack && itemsByID[$0.id] == nil }.map(\.item) ?? []
        guard !restored.isEmpty else { return }
        for item in restored {
            itemsByID[item.id] = item
            itemsByCategory[item.category, default: []].append(item)
            itemsByCategory[item.category]?.sort { $0.frees > $1.frees }
        }
        addUpLists()
    }

    /// One thing at a time, in the order asked for.
    private func workInTrash(_ action: TrashAction, on ids: Set<CleanRecord.ID>) {
        let previous = trashWork
        if action != .look { workingOn = ids.first }
        trashWork = Task {
            await previous?.value
            let report = report.flatMap { ids.contains($0.id) ? $0 : nil }, history = history
            // Once the history has been cleared, the last clean can still be undone but mustn't be saved again.
            let cleaner = cleaner(saving: records.contains { $0.id == report?.id })
            // This session's last clean goes through its report, which knows more than what's saved.
            let saved = records.filter { ids.contains($0.id) && (cleaner == nil || $0.id != report?.id) }, root = root
            let (newReport, changed) = await Task.detached(priority: .userInitiated) {
                let newReport = report.flatMap { report in cleaner.map { cleaner in
                    switch action {
                    case .look: cleaner.refresh(report)
                    case .putBack(let only): cleaner.putBack(report, only: only)
                    case .deleteForGood: cleaner.emptyFromTrash(report)
                    }
                } }
                let changed = saved.map { history.apply(action, to: $0) }
                return (newReport, changed)
            }.value
            // A new scan may have started in the meantime, and it begins without a report.
            if let newReport, self.report?.id == newReport.id { self.report = newReport }
            for record in changed + [newReport.flatMap(CleanRecord.init)].compactMap({ $0 }) {
                if let i = records.firstIndex(where: { $0.id == record.id }), records[i] != record { records[i] = record }
            }
            if action != .look { workingOn = nil }
            if result != nil { measureFreeSpace(at: root, afterDeleting: action == .deleteForGood) }
            relistRestored()
        }
    }

    /// Apart from the work itself, because macOS can take a few seconds to count deleted space as free.
    private func measureFreeSpace(at root: String, afterDeleting: Bool) {
        Task {
            let free = await Task.detached { afterDeleting ? FreeSpace.settled(root) : FreeSpace.now(root) }.value
            if root == self.root { freeNow = free }
        }
    }

    func finishReview() { isReviewing = false }

    /// Things can change while another app is in front: access granted, or the Trash emptied in Finder.
    func becameActive() {
        hasFullDiskAccess = FullDiskAccess.isGranted
        checkTrash()
    }

    // MARK: Opening other apps

    func showInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    func openTrash() { NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash")) }
    func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.showsHiddenFiles = true
        panel.prompt = "Scan"; panel.message = "Choose a folder to scan. Scanning only reads; nothing is changed."
        if panel.runModal() == .OK, let url = panel.url { startScan(.folder(url.path)) }
    }
}

extension ScanOptions {
    static var saved: ScanOptions {
        var o = ScanOptions()
        let d = UserDefaults.standard
        if d.object(forKey: "projectIdleDays") != nil {
            o.projectIdleDays = d.integer(forKey: "projectIdleDays")
            o.largeFileBytes = Int64(d.integer(forKey: "largeFileMegabytes")) * 1_000_000
            o.largeFileIdleDays = d.integer(forKey: "largeFileIdleDays")
            o.downloadIdleDays = d.integer(forKey: "downloadIdleDays")
        }
        return o
    }
    func save() {
        let d = UserDefaults.standard
        d.set(projectIdleDays, forKey: "projectIdleDays")
        d.set(Int(largeFileBytes / 1_000_000), forKey: "largeFileMegabytes")
        d.set(largeFileIdleDays, forKey: "largeFileIdleDays")
        d.set(downloadIdleDays, forKey: "downloadIdleDays")
    }
}
