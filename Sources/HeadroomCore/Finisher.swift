import Foundation

/// Turns what the scan found into items a person can judge: who owns them, when they were last used,
/// what deleting them means and how much space comes back.
final class Finisher {
    private let scan: Scan
    private let env: ScanEnvironment
    private let options: ScanOptions
    private let home: String
    private let roots: [Node]
    private let docker: ToolListing
    private let simulators: ToolListing

    private var orderOf: [Int32] = []
    private var ledger = ShareLedger()
    private var openFiles = OpenFiles.none
    private var projects: [ObjectIdentifier: Project] = [:]

    private struct Project { var name: String; var path: String; var changed: Date?; var gitIndex: GitIndex; var inUseBy: String? }
    private enum GitIndex { case none, unreadable, data(Data) }
    private lazy var references = findReferences()

    init(scan: Scan, roots: [Node], docker: ToolListing, simulators: ToolListing) {
        self.scan = scan; env = scan.env; options = scan.options; home = scan.home
        self.roots = roots; self.docker = docker; self.simulators = simulators
    }

    func finish(into result: ScanResult) {
        number()
        buildLedger()
        openFiles = env.openFiles()

        var items = scan.claims.compactMap(item(for:))
        items += leftovers(existing: &items)
        items += unidentified(excluding: Set(items.compactMap(\.path)))
        items += docker.items + simulatorItems()

        for i in items.indices { judge(&items[i]) }
        if result.wasStopped {
            // With folders left unread, there's no telling whether a project is really idle.
            for i in items.indices where items[i].suggested {
                items[i].suggested = false; items[i].note = "The scan was stopped before it finished, so nothing is selected for you."
            }
        }
        items = items.filter { $0.onDisk >= options.smallestItem || $0.category == .leftovers || $0.category == .docker }
        items.sort { ($0.frees, $0.onDisk, $1.id) > ($1.frees, $1.onDisk, $0.id) }

        result.roots = roots
        result.items = items
        result.ledger = ledger
        result.unseen = groupUnseen(scan.unseen + docker.unseen + simulators.unseen)
        result.fileCount = roots.reduce(0) { $0 + $1.files }
        result.measured = roots.reduce(0) { $0 + $1.total }
        result.sharedTwice = doubleCounted()
        let root: String = if case .folder(let path) = scan.scope { path } else { home }
        result.volume = .at(root)
        result.snapshots = FreeSpace.localSnapshots(root)
        result.areas = areas(result)
    }

    // MARK: Totals

    /// Gives every folder a place in the tree, so "everything inside X" is a range, and adds up sizes.
    private func number() {
        var next: Int32 = 0
        func visit(_ node: Node) {
            node.order = next; next += 1
            var total = node.ownBytes, exclusive = node.exclusive, files = node.files, newest = max(node.newestAnything, node.newestFile)
            for child in node.children {
                visit(child)
                total += child.total; exclusive += child.exclusive; files += child.files
                newest = max(newest, child.newestAnything)
            }
            node.total = total; node.exclusive = exclusive; node.files = files; node.newestAnything = newest
            node.end = next
            let index = Int(node.index)
            if orderOf.count <= index { orderOf.append(contentsOf: repeatElement(0, count: index + 1 - orderOf.count)) }
            orderOf[index] = node.order
        }
        roots.forEach(visit)
    }

    private func buildLedger() {
        var entries = scan.shareEntries
        for i in entries.indices { entries[i].order = orderOf[Int(entries[i].order)] }
        entries.sort { $0.order < $1.order }
        ledger.entries = entries
    }

    private func range(_ node: Node) -> Range<Int> {
        func firstIndex(atLeast order: Int32) -> Int {
            var low = 0, high = ledger.entries.count
            while low < high {
                let mid = (low + high) / 2
                if ledger.entries[mid].order < order { low = mid + 1 } else { high = mid }
            }
            return low
        }
        return firstIndex(atLeast: node.order)..<firstIndex(atLeast: node.end)
    }

    /// What du would report for this folder: clones in full, hard links once.
    private func onDisk(_ node: Node, _ shares: Range<Int>) -> Int64 {
        var links: Set<UInt64> = []
        return ledger.entries[shares].reduce(node.exclusive) { sum, e in
            e.key >> 63 == 1 && !links.insert(e.key).inserted ? sum : sum + e.bytes
        }
    }

    /// Folder sizes count a clone once per copy. This is how much that overstates the total.
    private func doubleCounted() -> Int64 {
        var largest: [UInt64: Int64] = [:]
        var sum: Int64 = 0
        for e in ledger.entries where e.key >> 63 == 0 && e.refs != .max {
            sum += e.bytes
            largest[e.key] = max(largest[e.key] ?? 0, e.bytes)
        }
        return sum - largest.values.reduce(0, +)
    }

    private func areas(_ result: ScanResult) -> [(area: DiskArea, bytes: Int64)] {
        guard case .wholeMac = scan.scope else { return [] }
        var bytes: [DiskArea: Int64] = [:]
        for root in roots {
            if root.name != home {
                bytes[env.temporaryFolders.contains(root.name) ? .caches : .apps, default: 0] += root.total
                continue
            }
            bytes[.yourFiles, default: 0] += root.ownBytes
            for child in root.children {
                if child.name == "Library" {
                    for part in child.children {
                        bytes[part.name == "Caches" || part.name == "Logs" ? .caches : .appData, default: 0] += part.total
                    }
                    bytes[.appData, default: 0] += child.ownBytes
                } else if child.name == "Applications" { bytes[.apps, default: 0] += child.total }
                else { bytes[child.name.hasPrefix(".") ? .hidden : .yourFiles, default: 0] += child.total }
            }
        }
        // The disk is shared by several volumes. Everything of yours is on this one; the rest is macOS.
        let measured = result.measured - result.sharedTwice
        let mine = FreeSpace.usedByVolume(home) ?? result.volume.used
        bytes[.macOS] = max(0, result.volume.used - mine)
        bytes[.notScanned] = max(0, mine - measured)
        return DiskArea.allCases.map { ($0, bytes[$0] ?? 0) }
    }

    /// Dozens of private macOS folders would bury the entries that matter, so they're listed as one.
    private func groupUnseen(_ all: [Unseen]) -> [Unseen] {
        var kept: [Unseen] = [], system = 0
        for u in Set(all) {
            if u.reason == .denied, let path = u.path, path.hasPrefix(home + "/Library/") { system += 1; continue }
            if u.reason == .denied, let path = u.path {
                let names = ["photoslibrary": "Photos library", "musiclibrary": "Music library", "tvlibrary": "TV library"]
                let ext = (path as NSString).pathExtension
                kept.append(Unseen(place: names[ext] ?? Format.path(path, home: home), path: path, reason: .needsFullDiskAccess,
                                   detail: names[ext] == nil ? "macOS didn't let the app read this folder." : "Measured with Full Disk Access, never offered."))
                continue
            }
            kept.append(u)
        }
        if system > 0 {
            kept.append(Unseen(place: "Private data in your Library", path: home + "/Library", reason: .needsFullDiskAccess,
                               detail: "\(Format.count(system, "folder")) that macOS and its apps keep to themselves, such as Safari, Siri and Home."))
        }
        return kept.sorted { $0.place.localizedStandardCompare($1.place) == .orderedAscending }
    }

    // MARK: Items

    private func item(for claim: Scan.Claim) -> CleanItem? {
        let identity: FileIdentity, onDisk: Int64, exclusive: Int64, shares: Range<Int>, written: Date
        if let node = claim.node {
            shares = range(node)
            identity = node.identity; onDisk = self.onDisk(node, shares); exclusive = node.exclusive
            written = Self.date(node.newestAnything)
        } else if let e = claim.file {
            identity = FileIdentity(device: e.device, inode: e.inode)
            onDisk = e.allocated
            exclusive = e.links > 1 ? 0 : e.privateBytes
            let start = ledger.entries.count
            if e.links > 1 {
                ledger.entries.append(.init(key: ShareLedger.hardLinkKey(e.inode), bytes: e.allocated, refs: e.links, order: .max))
            } else if e.allocated > e.privateBytes {
                ledger.entries.append(.init(key: e.cloneID, bytes: e.allocated - e.privateBytes, refs: e.cloneRefs > 1 ? e.cloneRefs : .max, order: .max))
            }
            shares = start..<ledger.entries.count
            written = Self.date(e.modified)
        } else { return nil }
        guard onDisk >= options.smallestItem else { return nil }

        let name = (claim.path as NSString).lastPathComponent
        var item = CleanItem(id: claim.path, category: claim.category, name: name, path: claim.path, what: "", owner: .unknown,
                             lastUsed: LastUsed(written, .written), consequence: .unknown, consequenceDetail: "",
                             onDisk: onDisk, frees: exclusive + ledger.released([shares]),
                             removal: .trash(identity, isDirectory: claim.node != nil))
        item.exclusive = exclusive
        item.shares = shares
        item.modified = claim.file?.modified

        switch claim.kind {
        case .location(let rule): describe(&item, rule, claim)
        case .project(let rule, let lock): describe(&item, rule, lock: lock, claim)
        case .browserCache, .containerCache:
            item.what = "Files the app keeps so it loads faster."
            item.consequence = .rebuilt
            item.consequenceDetail = "The app makes them again as you use it."
            item.suggested = true
            if case .containerCache = claim.kind {
                let id = claim.path.dropFirst((home + "/Library/Containers/").count).prefix { $0 != "/" }
                item.owner = owner(for: String(id)) ?? Owner(String(id), .unknown)
                item.name = "\(item.owner.name) cache"
            } else {
                item.owner = supportOwner(claim.path) ?? .unknown
            }
        case .temporary:
            let age = env.now.timeIntervalSince(written)
            guard age > Double(options.temporaryIdleDays) * 86_400 else { return nil }
            var s = stat()
            guard lstat(claim.path, &s) == 0, s.st_uid == getuid() else { return nil }
            item.owner = owner(for: name) ?? .unknown
            item.what = "Left in a temporary folder by \(item.owner.kind == .unknown ? "a program that has probably finished with it" : item.owner.name)."
            item.consequence = .unknown
            item.consequenceDetail = "Programs shouldn't rely on temporary files, but the app can't tell what this one is."
            item.note = "The app can't tell what it is."
        case .largeFile:
            guard idle(&item, claim, days: options.largeFileIdleDays) else { return nil }
            item.what = "One of your files."
            item.owner = fileOwner(claim)
            item.consequence = .gone
            item.consequenceDetail = "It's yours, so only you know whether there's another copy."
            cloudWarning(&item)
        case .installer:
            guard idle(&item, claim, days: 14) else { return nil }
            item.what = "A disk image or installer. Once an app is installed you rarely need it again."
            item.owner = fileOwner(claim)
            item.consequence = .unknown
            item.consequenceDetail = "You may be able to download it again from wherever you got it."
            item.note = "The app can't tell whether it's still available to download."
            cloudWarning(&item)
        case .oldDownload:
            guard idle(&item, claim, days: options.downloadIdleDays) else { return nil }
            item.what = claim.node == nil ? "A file in your Downloads folder." : "A folder in your Downloads folder."
            if let node = claim.node, let warning = repositoryWarning(node) { item.what += warning }
            item.owner = Owner("You", .project)
            item.consequence = .unknown
            item.consequenceDetail = "You may be able to download it again from wherever you got it."
            item.note = "It's one of your files, so it's your decision."
            cloudWarning(&item)
        }
        return item
    }

    /// Fills in when something was last opened or changed. Returns whether that's long enough ago to list it.
    private func idle(_ item: inout CleanItem, _ claim: Scan.Claim, days: Int) -> Bool {
        let cutoff = env.now.addingTimeInterval(-Double(days) * 86_400)
        let changed = claim.file.map { Self.date($0.modified) } ?? claim.node.map { Self.date($0.newestAnything) } ?? .distantPast
        if let opened = env.lastOpened(claim.path) {
            // Programs can write to a file without macOS counting it as opened.
            item.lastUsed = opened >= changed ? LastUsed(opened, .opened) : LastUsed(changed, .written)
            return max(opened, changed) < cutoff
        }
        // Without a record of use, be cautious and go by whichever is newer: arrival or last change.
        let created = claim.file.map { Self.date($0.created) } ?? .distantPast
        item.lastUsed = LastUsed(max(created, changed), .notRecorded)
        return max(created, changed) < cutoff
    }

    private func cloudWarning(_ item: inout CleanItem) {
        guard let path = item.path, FileManager.default.isUbiquitousItem(at: URL(fileURLWithPath: path)) else { return }
        item.consequence = .gone
        item.consequenceDetail = "It's in iCloud, so deleting it here deletes it from your other devices too."
    }

    private func fileOwner(_ claim: Scan.Claim) -> Owner {
        if let root = repository(above: claim.parent) { return Owner(project(root).name, .project) }
        return Owner(Format.path((claim.path as NSString).deletingLastPathComponent, home: home), .project)
    }

    // MARK: Known places

    private func describe(_ item: inout CleanItem, _ rule: LocationRule, _ claim: Scan.Claim) {
        let name = item.name
        item.what = rule.what
        item.consequence = rule.consequence
        item.consequenceDetail = rule.detail
        item.suggested = rule.suggest
        item.note = rule.note

        switch rule.path {
        case "Library/Caches", "Library/Caches/Google":
            describeCache(&item, name, parent: rule.path == "Library/Caches" ? nil : "Google")
        case "Library/Logs":
            item.owner = name == "DiagnosticReports" ? Owner("macOS", .macOS) : owner(for: name) ?? .unknown
            if name == "DiagnosticReports" { item.what = "Reports macOS wrote when an app crashed or hung." }
            item.name = item.owner.kind == .unknown ? name : "\(item.owner.name) logs"
        case "Library/Caches/JetBrains":
            item.owner = Owner(Self.spaced(name), .app)
            item.name = "\(Self.spaced(name)) indexes and Local History"
            item.usedByApps = "com.jetbrains."
            if env.runningApps.contains(where: { $0.hasPrefix("com.jetbrains.") }) { item.inUseBy = "A JetBrains app" }
        case "Library/Developer/Xcode/DerivedData":
            item.owner = Owner("Xcode", .app, bundleID: "com.apple.dt.xcode")
            if let path = item.path, let info = NSDictionary(contentsOfFile: path + "/info.plist"), let workspace = info["WorkspacePath"] as? String {
                let project = ((workspace as NSString).lastPathComponent as NSString).deletingPathExtension
                item.owner = Owner(project, .project)
                item.name = "\(project) build data"
                if !FileManager.default.fileExists(atPath: workspace) { item.what += " The project is no longer at \(Format.path(workspace, home: home))." }
            }
        default:
            item.owner = Owner(rule.tool, .tool)
            if case .whole = rule.shape { item.name = "\(rule.tool) \(rule.category == .packages ? "downloads" : name)" }
            if rule.path == ".cargo/registry/src" { item.name = "Cargo unpacked sources" }
            if rule.path == ".npm/_npx" { item.name = "npx packages" }
            if rule.category == .logs { item.name = "\(rule.tool) logs" }
            if rule.path == ".nvm/.cache/src" { item.name = "\(name) source and build files" }
            if rule.category == .toolchains { describeVersion(&item, rule, name) }
        }
    }

    private func describeCache(_ item: inout CleanItem, _ name: String, parent: String?) {
        if name.hasPrefix("com.apple.SwiftUI.Drag-") {
            item.owner = Owner("macOS", .macOS)
            item.name = "Drag and drop copy"
            item.what = "A copy macOS made while something was being dragged between apps."
            item.consequence = .unknown
            item.consequenceDetail = "The drag is long finished, but the app can't confirm the original still exists."
            item.suggested = false
            item.note = "Check inside first."
            return
        }
        if parent == "Google", name.hasPrefix("AndroidStudio"), let rule = Rules.locations.first(where: { $0.path == "Library/Caches/JetBrains" }) {
            // Android Studio is built on a JetBrains editor and keeps the same Local History.
            item.owner = Owner(Self.spaced(name).replacingOccurrences(of: "AndroidStudio", with: "Android Studio"), .app, bundleID: "com.google.android.studio")
            item.name = "\(item.owner.name) indexes and Local History"
            item.what = "Indexes for Android Studio, plus its Local History of your edits."
            item.consequence = rule.consequence; item.consequenceDetail = rule.detail; item.suggested = false; item.note = rule.note
            return
        }
        if let owner = owner(for: name) ?? parent.flatMap({ self.owner(for: $0 + " " + name) }) {
            item.owner = owner
            item.name = "\(owner.name) cache"
            item.what = "Files \(owner.name) keeps so it loads faster."
            item.consequence = .rebuilt
            item.consequenceDetail = "\(owner.name) makes them again as you use it. It may be slower the first time."
            if name.hasSuffix(".ShipIt") {
                item.name = "\(owner.name) update files"
                item.what = "An update \(owner.name) downloaded and has probably installed."
                item.consequence = .download
                item.consequenceDetail = "\(owner.name) downloads its next update as usual."
            }
        } else {
            item.what = "A cache folder. The app can't tell which program made it."
            item.consequence = .unknown
            item.consequenceDetail = "Caches are meant to be replaceable, but the app can't confirm it for this one."
            item.suggested = false
            item.note = "The app can't tell what it belongs to."
        }
    }

    private func describeVersion(_ item: inout CleanItem, _ rule: LocationRule, _ name: String) {
        item.name = rule.path.hasSuffix("candidates") || rule.path.hasSuffix("installs")
            ? "\(((item.path! as NSString).deletingLastPathComponent as NSString).lastPathComponent) \(name)" : "\(rule.tool == "nvm" ? "Node " : "")\(name)"
        item.lastUsed.basis = .notRecorded
        let folder = (item.path! as NSString).deletingLastPathComponent
        // `current` links to the version in use; nvm keeps the choice in a file.
        let current = (try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/current")).map { ($0 as NSString).lastPathComponent }
        let nvm = rule.path.hasPrefix(".nvm") ? (try? String(contentsOfFile: home + "/.nvm/alias/default", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let isDefault = current == name || nvm.map { choice in
            // "node" means the newest version; "20" means the newest 20.x.
            let wanted = choice.hasPrefix("v") ? String(choice.dropFirst()) : choice
            let versions = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("v") }
            let matching = ["node", "stable"].contains(wanted) ? versions
                : versions.filter { $0 == "v" + wanted || $0.hasPrefix("v" + wanted + ".") }
            // An alias such as "lts/*" can't be worked out here, so treat every version as possibly the default.
            guard !matching.isEmpty else { return true }
            return matching.max { $0.compare($1, options: .numeric) == .orderedAscending } == name
        } ?? false
        if isDefault { item.inUseBy = "\(rule.tool), as your default version" }
    }

    // MARK: Projects

    private func describe(_ item: inout CleanItem, _ rule: Rules.ProjectRule, lock: String?, _ claim: Scan.Claim) {
        let root = repository(above: claim.parent) ?? claim.parent
        let project = project(root)
        let inside = claim.path.hasPrefix(project.path + "/") ? String(claim.path.dropFirst(project.path.count + 1)) : item.name
        item.name = inside
        item.owner = Owner(project.name, .project)
        item.what = rule.what
        item.lastUsed = LastUsed(project.changed, .projectChanged)
        item.consequence = rule.consequence
        item.suggested = true

        // Workspaces keep one lockfile at the top of the repository.
        var lock = lock
        var folder: Node? = claim.parent
        while lock == nil, !rule.locks.isEmpty, let f = folder, f !== root {
            folder = f.parent
            if let above = folder { lock = rule.locks.first { access(above.path + "/" + $0, F_OK) == 0 } }
        }
        item.consequenceDetail = rule.folder == "node_modules"
            ? rule.detail.replacingOccurrences(of: "%@", with: Rules.installCommand(lock: lock)) : rule.detail

        if !rule.locks.isEmpty, lock == nil {
            item.suggested = false
            if rule.folder == ".venv" {
                item.consequence = .unknown
                item.consequenceDetail = "There's no list of packages in the project, so the app can't tell how you'd make it again."
                item.note = "The project has no requirements file."
            } else {
                item.note = "The project has no lockfile, so you might not get the same versions back."
            }
        }
        switch isTracked(claim.path, project) {
        case true?:
            item.suggested = false
            item.consequence = .gone
            item.consequenceDetail = "It's saved in the project's Git history, so deleting it shows up as a change to the project."
            item.note = "The project keeps this folder in Git."
        case nil:
            item.suggested = false
            item.note = "The app couldn't check whether the project keeps this folder in Git."
        case false?: break
        }
        if let changed = project.changed {
            let days = env.now.timeIntervalSince(changed) / 86_400
            if days < Double(options.projectIdleDays) {
                item.suggested = false
                item.note = "This project was changed or built \(Format.age(changed, now: env.now).lowercased())."
            }
        } else {
            item.suggested = false
            item.note = "The app can't tell when you last worked on this project."
        }
        if item.suggested, let how = references.first(where: { $0.text.contains(project.path + "/") || $0.text.hasSuffix(project.path) })?.how {
            item.suggested = false
            item.note = "\(how) this project, so something may still depend on it."
        }
        if item.suggested, [".venv", "node_modules"].contains(rule.folder), let node = claim.node, let warning = repositoryWarning(node) {
            item.suggested = false
            item.note = warning.trimmingCharacters(in: .whitespaces)
        }
        if rule.folder == ".terraform", let workspace = try? String(contentsOfFile: claim.path + "/environment", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !workspace.isEmpty, workspace != "default" {
            item.suggested = false
            item.consequenceDetail += " Terraform would also forget that you're in the \(workspace) workspace and go back to the default one."
            item.note = "It remembers which workspace you chose."
        }
        item.project = project.path
        item.inUseBy = project.inUseBy
    }

    /// Nil unless there's a Git repository somewhere inside.
    private func repositoryWarning(_ folder: Node) -> String? {
        var count = 0
        func visit(_ node: Node) { if node.isRepository { count += 1 }; node.children.forEach(visit) }
        visit(folder)
        return count == 0 ? nil : " It contains \(Format.count(count, "Git repository", "Git repositories")), which may hold work that isn't saved anywhere else."
    }

    /// Places that say how something gets run. A project can be in daily use without ever being edited.
    private func findReferences() -> [(how: String, text: String)] {
        func full(_ text: String) -> String {
            ["${HOME}/", "$HOME/", "~/"].reduce(text) { $0.replacingOccurrences(of: $1, with: home + "/") }
        }
        var found = (Self.jobs(in: [home + "/Library/LaunchAgents"]) + env.scheduled()).map { (how: "A scheduled job refers to", text: full($0)) }
        for file in [".zshrc", ".zprofile", ".zshenv", ".bash_profile", ".bashrc", ".profile"] {
            if let text = try? String(contentsOfFile: home + "/" + file, encoding: .utf8) { found.append(("Your terminal's settings refer to", full(text))) }
        }
        for folder in [home + "/bin", home + "/.local/bin", "/usr/local/bin", "/opt/homebrew/bin"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: folder + "/" + name) else { continue }
                found.append(("The \(name) command comes from", target.hasPrefix("/") ? target : (folder + "/" + target as NSString).standardizingPath))
            }
        }
        return found
    }

    /// Every piece of text in the launchd job files in `folders`.
    static func jobs(in folders: [String]) -> [String] {
        func strings(_ value: Any) -> [String] {
            switch value {
            case let s as String: [s]
            case let list as [Any]: list.flatMap(strings)
            case let table as [String: Any]: table.values.flatMap(strings)
            default: []
            }
        }
        return folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".plist") }
                .flatMap { NSDictionary(contentsOfFile: folder + "/" + $0).map(strings) ?? [] }
        }
    }

    private func repository(above node: Node) -> Node? {
        var current: Node? = node
        while let n = current { if n.isRepository, n.name != home { return n }; current = n.parent }
        return nil
    }

    private func project(_ root: Node) -> Project {
        if let known = projects[ObjectIdentifier(root)] { return known }
        let path = root.path
        var name = (path as NSString).lastPathComponent
        var gitFolder: String? = path + "/.git"
        if let link = try? String(contentsOfFile: path + "/.git", encoding: .utf8), link.hasPrefix("gitdir: ") {
            // A Git worktree: a second working copy of another project.
            let target = link.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
            let folder = target.hasPrefix("/") ? target : (path + "/" + target as NSString).standardizingPath
            gitFolder = folder
            if let range = folder.range(of: "/.git/worktrees/") {
                name = "\((String(folder[..<range.lowerBound]) as NSString).lastPathComponent): \(name)"
            }
        }
        // The newest of: any source file, anything a build or install wrote, and the last commit or checkout.
        var newest: Int64 = 0
        func visit(_ node: Node) {
            newest = max(newest, node.newestFile)
            for child in node.children where !child.isRepository && !child.isGitData && child.name != ".git" {
                if child.isClaimed { newest = max(newest, child.newestAnything) } else { visit(child) }
            }
        }
        visit(root)
        if let gitFolder {
            var s = stat()
            if stat(gitFolder + "/logs/HEAD", &s) == 0 { newest = max(newest, Int64(s.st_mtimespec.tv_sec)) }
        }
        var gitIndex = GitIndex.none
        if let index = gitFolder.map({ $0 + "/index" }) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: index), options: .mappedIfSafe) { gitIndex = .data(data) }
            else if FileIdentity.current(index) != nil || errno == EACCES || errno == EPERM { gitIndex = .unreadable }
        }
        let project = Project(name: name, path: path, changed: newest > 0 ? Self.date(newest) : nil,
                              gitIndex: gitIndex,
                              inUseBy: openFiles.user(of: path))
        projects[ObjectIdentifier(root)] = project
        return project
    }

    /// Whether Git tracks files in this folder. Reads Git's index directly, because running git inside
    /// someone's project can run code from that project's settings. Nil if the index can't be read.
    private func isTracked(_ path: String, _ project: Project) -> Bool? {
        let index: Data
        switch project.gitIndex {
        case .none: return false
        case .unreadable: return nil
        case .data(let data): index = data
        }
        guard index.count > 12 else { return false }
        guard index.prefix(4) == Data("DIRC".utf8) else { return nil }
        let version = index[index.startIndex + 7]
        guard version == 2 || version == 3 else { return nil }  // version 4 shortens its paths
        let relative = String(path.dropFirst(project.path.count + 1)) + "/"
        var start = index.startIndex
        let needle = Data(relative.utf8)
        while let hit = index.range(of: needle, in: start..<index.endIndex) {
            // Two bytes of flags sit right before a path. If the byte before is a control character it can't
            // be the middle of a longer path, so this is the start of one.
            let before = index[hit.lowerBound - 1]
            if before < 0x20 { return true }
            // The low byte of the flags field is the path length, which can look like a letter.
            let flags = Int(index[hit.lowerBound - 2]) & 0x0F
            let length = flags << 8 | Int(before)
            let end = index[hit.lowerBound...].firstIndex(of: 0) ?? index.endIndex
            if length == end - hit.lowerBound || length == 0xFFF { return true }
            start = hit.upperBound
        }
        return false
    }

    // MARK: Removed apps

    private func leftovers(existing: inout [CleanItem]) -> [CleanItem] {
        guard let library = node(home + "/Library") else { return [] }
        let preferences = (try? FileManager.default.contentsOfDirectory(atPath: home + "/Library/Preferences")) ?? []
        /// The identifier of a removed app, if that's what this name belongs to.
        func removedApp(_ name: String) -> String? {
            var id = AppIndex.normalise(name)
            if !AppIndex.looksLikeBundleID(id) {
                // A plain name such as "OpenEmu" needs a matching settings file to go with it.
                let squashed = name.lowercased().replacingOccurrences(of: " ", with: "")
                guard env.apps.app(for: name) == nil, squashed.count > 3,
                      let match = preferences.map(AppIndex.normalise).first(where: {
                          AppIndex.looksLikeBundleID($0) && $0.split(separator: ".").last?.lowercased() == squashed
                      }) else { return nil }
                id = match
            }
            guard !id.lowercased().hasPrefix("com.apple."), env.apps.app(for: id) == nil, !env.apps.mayStillBeNeeded(id) else { return nil }
            return id
        }

        var found: [CleanItem] = []
        // Caches were already listed; move the ones whose app is gone.
        for i in existing.indices where existing[i].category == .appCaches && existing[i].owner.kind == .unknown {
            guard let path = existing[i].path, path.hasPrefix(home + "/Library/Caches/"),
                  let id = removedApp((path as NSString).lastPathComponent) else { continue }
            existing[i].category = .leftovers
            existing[i].owner = Owner(Self.friendly(id), .app, bundleID: id)
            existing[i].name = "\(Self.friendly(id)) cache"
            existing[i].what = "A cache left by an app that's no longer on this Mac."
            existing[i].consequence = .gone
            existing[i].consequenceDetail = "Nothing makes it again unless you reinstall the app."
            existing[i].note = "Check that you no longer use the app."
        }
        let places: [(String, String)] = [
            ("Application Support", "settings and data"), ("HTTPStorages", "web data"), ("WebKit", "web data"),
            ("Saved Application State", "saved windows"), ("Containers", "settings and data"),
        ]
        for (place, noun) in places {
            guard let folder = library.children.first(where: { $0.name == place }) else { continue }
            for child in folder.children {
                guard let id = removedApp(child.name) else { continue }
                let shares = range(child), size = onDisk(child, shares)
                guard size > 0 else { continue }
                var item = CleanItem(id: child.path, category: .leftovers, name: "\(Self.friendly(id)) \(noun)", path: child.path,
                                     what: "Files left by an app that's no longer on this Mac.",
                                     owner: Owner(Self.friendly(id), .app, bundleID: id),
                                     lastUsed: LastUsed(Self.date(child.newestAnything), .written), consequence: .gone,
                                     consequenceDetail: "Settings and anything you saved inside the app are lost. They'd matter if you reinstalled it.",
                                     onDisk: size, frees: child.exclusive + ledger.released([shares]),
                                     removal: .trash(child.identity, isDirectory: true), note: "Check that you no longer use the app.")
                item.exclusive = child.exclusive; item.shares = shares
                found.append(item)
            }
        }
        // A few kilobytes from an old app isn't worth anyone's time.
        var totals: [String: Int64] = [:]
        for item in found + existing where item.category == .leftovers { totals[item.owner.bundleID ?? "", default: 0] += item.onDisk }
        return found.filter { totals[$0.owner.bundleID ?? "", default: 0] >= options.smallestItem && $0.onDisk >= 100_000 }
    }

    // MARK: Large folders nothing else explains

    private func unidentified(excluding listed: Set<String>) -> [CleanItem] {
        var folders: [Node] = []
        if let root = node(home) { folders += root.children.filter { $0.name.hasPrefix(".") } }
        for place in ["Application Support", "Containers"] {
            if let folder = node(home + "/Library/" + place) { folders += folder.children }
        }
        for place in [".cache", ".local/share", ".config"] {
            if let folder = node(home + "/" + place) { folders += folder.children }
        }
        if let library = node(home + "/Library") {
            folders += library.children.filter { !["Application Support", "Containers", "Caches", "Logs"].contains($0.name) }
        }
        return folders.compactMap { folder in
            let path = folder.path
            guard !listed.contains(path), !folder.isClaimed, ![".cache", ".local", ".config", ".Trash"].contains(folder.name) else { return nil }
            var claimed: Int64 = 0
            func visit(_ node: Node) { if node.isClaimed { claimed += node.total } else { node.children.forEach(visit) } }
            visit(folder)
            guard folder.total - claimed >= options.unidentifiedBytes else { return nil }

            let shares = range(folder), size = onDisk(folder, shares)
            var item = CleanItem(id: path, category: .unidentified, name: (path as NSString).lastPathComponent, path: path, what: "", owner: .unknown,
                                 lastUsed: LastUsed(Self.date(folder.newestAnything), .written), consequence: .unknown,
                                 consequenceDetail: "It could hold settings, history or work that exists nowhere else.",
                                 onDisk: size, frees: folder.exclusive + ledger.released([shares]),
                                 removal: .trash(folder.identity, isDirectory: true), note: "The app can't tell what's safe here.")
            item.exclusive = folder.exclusive; item.shares = shares
            let bare = folder.name.hasPrefix(".") ? String(folder.name.dropFirst()) : folder.name

            if let reason = scan.policy.protection(of: path) {
                item.what = "Personal data or files macOS needs. It's here to explain the space it takes."
                item.consequenceDetail = reason
                item.removal = .notOffered(reason)
            } else if let rule = Rules.locations.first(where: { home + "/" + $0.path == path }) {
                item.owner = Owner(rule.tool, .tool)
                item.what = "Where \(rule.tool) keeps everything it installs. The parts that can be cleared are in the other lists."
                item.removal = .notOffered("Clearing the whole folder would remove \(rule.tool) itself.")
            } else if let owner = owner(for: bare) ?? env.apps.sharedOwner(for: bare).map({ Owner($0, .app) }) {
                item.owner = owner
                // A hidden folder is matched on its name alone, which isn't proof.
                item.what = owner.kind == .macOS ? "Files that belong to macOS."
                    : folder.name.hasPrefix(".") ? "Going by its name, data for \(owner.name), which is installed on this Mac."
                    : "Data for \(owner.name), which is installed on this Mac."
                item.consequence = .gone
                item.consequenceDetail = "Deleting it could lose settings, accounts, games or downloads stored in the app."
                item.removal = .notOffered(owner.kind == .macOS ? "macOS manages these files." : "Clear space from inside \(owner.name) instead.")
            } else {
                item.what = "The app doesn't recognise this folder. Open it in Finder to see what's inside."
            }
            if let warning = repositoryWarning(folder) { item.what += warning }
            return item
        }
    }

    private func simulatorItems() -> [CleanItem] {
        var items = simulators.items
        for (folder, id) in simulators.folders {
            guard let node = node(folder), let i = items.firstIndex(where: { $0.id == id }) else { continue }
            let shares = range(node)
            items[i].onDisk = onDisk(node, shares)
            items[i].exclusive = node.exclusive; items[i].shares = shares
            items[i].frees = node.exclusive + ledger.released([shares])
        }
        return items
    }

    // MARK: Judgement

    /// The last word on whether an item is selected by default. Every condition has to hold.
    private func judge(_ item: inout CleanItem) {
        if item.inUseBy == nil, case .trash = item.removal, let path = item.path {
            if let id = item.owner.bundleID?.lowercased(), env.runningApps.contains(id) { item.inUseBy = item.owner.name }
            else { item.inUseBy = openFiles.user(of: path) }
        }
        if case .trash = item.removal, let path = item.path, let reason = scan.policy.protection(of: path) {
            item.removal = .notOffered(reason)
        }
        guard item.suggested else { return }
        if item.removal.isPermanent {
            item.suggested = false; item.note = "It can't go to the Trash, so it's never selected for you."
        } else if case .notOffered(let reason) = item.removal {
            item.suggested = false; item.note = reason
        } else if item.inUseBy != nil {
            item.suggested = false
        } else if !item.consequence.isReplaceable {
            item.suggested = false; item.note = item.note ?? "It can't be rebuilt or downloaded again."
        } else if item.owner.kind == .unknown {
            item.suggested = false; item.note = item.note ?? "The app can't tell what it belongs to."
        } else if item.owner.kind == .macOS {
            item.suggested = false; item.note = "macOS manages this itself and may put it straight back."
        }
    }

    // MARK: Names

    private func owner(for name: String) -> Owner? {
        let id = AppIndex.normalise(name)
        if id.lowercased().hasPrefix("com.apple.") || Self.macOSFolders.contains(id) { return Owner("macOS", .macOS) }
        if let app = env.apps.app(for: id) { return Owner(app.name, .app, bundleID: app.bundleID) }
        if let alias = Self.aliases[id.lowercased()], let app = env.apps.app(for: alias) { return Owner(app.name, .app, bundleID: app.bundleID) }
        return nil
    }

    private func supportOwner(_ path: String) -> Owner? {
        let parts = path.dropFirst((home + "/Library/Application Support/").count).split(separator: "/").map(String.init)
        guard let first = parts.first else { return nil }
        if let owner = owner(for: first) { return owner }
        if parts.count > 1 { return owner(for: first + " " + parts[1]) ?? owner(for: parts[1]) }
        return nil
    }

    private static let aliases = ["code": "Visual Studio Code", "vscode": "Visual Studio Code", "docker desktop": "Docker",
                                  "com.docker.docker": "Docker", "com.docker.install": "Docker"]
    private static let macOSFolders: Set<String> = [
        "GeoServices", "CloudKit", "FamilyCircle", "PassKit", "CrashReporter", "Dock", "Knowledge", "icdd", "CallHistoryDB",
        "CallHistoryTransactions", "FileProvider", "DifferentialPrivacy", "networkserviceproxy", "CloudDocs", "SyncServices",
        "familycircled", "Animoji", "App Store", "Automator", "Quick Look", "Metadata", "Biome", "Assistant", "LanguageModeling",
    ]

    private func node(_ path: String) -> Node? {
        for root in roots {
            if root.name == path { return root }
            guard path.hasPrefix(root.name + "/") else { continue }
            var current = root
            for part in path.dropFirst(root.name.count + 1).split(separator: "/") {
                guard let next = current.children.first(where: { $0.name == part }) else { return nil }
                current = next
            }
            return current
        }
        return nil
    }

    static func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

    /// "org.openemu.OpenEmu" becomes "OpenEmu".
    static func friendly(_ id: String) -> String {
        let generic: Set<String> = ["app", "mac", "macos", "desktop", "osx", "client", "helper"]
        let parts = id.split(separator: ".").map(String.init)
        func capitalised(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
        let part = parts.dropFirst().last { !generic.contains($0.lowercased()) } ?? parts.last ?? id
        // "Installer" on its own says nothing, so add the developer's name.
        let vague: Set<String> = ["installer", "updater", "launcher", "agent", "uninstaller", "setup", "service"]
        if vague.contains(part.lowercased()), parts.count > 2 { return capitalised(parts[1]) + " " + capitalised(part) }
        return capitalised(part)
    }
    /// "PyCharm2026.2" becomes "PyCharm 2026.2".
    static func spaced(_ name: String) -> String {
        guard let digit = name.firstIndex(where: \.isNumber), digit > name.startIndex else { return name }
        return name[..<digit] + " " + name[digit...]
    }
}

extension AppIndex {
    /// The installed apps from one developer, for folders named after the developer ("Google").
    func sharedOwner(for name: String) -> String? {
        let name = name.lowercased()
        guard name.count > 3, hasVendor(named: name) else { return nil }
        return "your \(name.prefix(1).uppercased() + name.dropFirst()) apps"
    }
}
