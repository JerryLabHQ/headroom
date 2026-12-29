import CDisk
import Foundation
import HeadroomCore

/// Every test reads the history through a new `CleanHistory`, as the app does after being quit and opened again.
func historyTests() {
    /// A sample home where everything suggested has been cleaned, and the app has been quit since.
    func cleaned(only suffixes: [String]? = nil) -> (home: SampleHome, before: [String: String], trash: FolderTrash, history: CleanHistory, record: CleanRecord) {
        let home = newSample(), result = home.scan(), before = manifest(home.path)
        let trash = FolderTrash(folder: newFolder("trash")), history = CleanHistory(folder: newFolder("history") + "/saved", trash: trash)
        let items = result.items.filter { item in suffixes.map { $0.contains { item.path!.hasSuffix($0) } } ?? item.suggested }
        _ = cleaner(result, home.environment, trash: trash, history: history).clean(items, ledger: result.ledger)
        return (home, before, trash, history, history.load().records[0])
    }
    func place(_ entry: CleanRecord.Entry) -> String { if case .trashed(let path) = entry.status { path } else { "" } }
    func status(_ record: CleanRecord) -> [CleanOutcome.Status] { record.entries.map(\.status) }

    t.section("Past cleans are remembered")

    t.test("a saved clean says what went, when, and how much space it was") {
        let home = newSample(), result = home.scan(), history = CleanHistory(folder: newFolder("history") + "/saved")
        let items = result.items.filter(\.suggested)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")), history: history).clean(items, ledger: result.ledger)
        t.equal(report.historyProblem, nil)
        let saved = history.load()
        t.equal(saved.records.count, 1, "cleans"); t.equal(saved.unreadable, 0, "unreadable")
        guard let record = saved.records.first else { return }
        t.equal(record, CleanRecord(report), "what was saved")
        t.equal(Set(record.entries.map(\.path)), Set(report.inTrash.map(\.item.path)), "items")
        t.equal(record.expected, report.expected, "space")
        t.expect(abs(record.date.timeIntervalSinceNow) < 60, "dated \(record.date)")
        // Two of the sample's folders are copies that share 6 MB, which only comes back when both go.
        t.expect(record.expected > record.entries.reduce(0) { $0 + $1.frees } + 5_000_000, "storage shared by copies wasn't counted")
        t.equal(record.space(record.entries), record.expected, "all of it")
        t.equal(record.isAtLeast(record.entries), false, "the total is known")
        t.equal(record.isAtLeast(Array(record.entries.dropFirst())), true, "part of it can be more than its items' own figures")
    }

    t.test("only you can read the saved list") {
        let c = cleaned(only: [".npm/_cacache"])
        let mode = (try FileManager.default.attributesOfItem(atPath: c.history.folder)[.posixPermissions] as? Int) ?? 0
        t.equal(mode, 0o700, "permissions")
    }

    t.test("a clean that removed nothing isn't listed") {
        let home = newSample(), result = home.scan(), history = CleanHistory(folder: newFolder("history"))
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        rename(item.path!, item.path! + "-moved")
        _ = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")), history: history).clean([item], ledger: result.ledger)
        t.equal(history.load().records.count, 0)
    }

    t.test("a clean that's cut short is already in the history") {
        let home = newSample(), result = home.scan(), history = CleanHistory(folder: newFolder("history"))
        var seen: [Int] = []
        let items = result.items.filter(\.suggested)
        _ = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")), history: history).clean(items, ledger: result.ledger) { _ in
            seen.append(history.load().records.first?.entries.count ?? 0)
            Thread.sleep(forTimeInterval: 0.05)
        }
        t.equal(seen, Array(1...items.count), "items saved after each one was moved")
    }

    t.test("cleaning still works when the history can't be saved, and says so") {
        let home = newSample(), result = home.scan(), blocked = newFolder("history") + "/in-the-way"
        try "a file".write(toFile: blocked, atomically: true, encoding: .utf8)
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")), history: CleanHistory(folder: blocked + "/saved"))
        let report = c.clean(result.items.filter(\.suggested), ledger: result.ledger)
        t.expect(report.historyProblem != nil, "said nothing")
        t.expect(!report.inTrash.isEmpty && report.problems.isEmpty, "the clean didn't finish")
        t.expect(c.putBack(report).inTrash.isEmpty, "couldn't put back")
    }

    t.test("things deleted by their own tool are listed as deleted") {
        let home = newSample(filled: false), folder = newFolder("docker"), history = CleanHistory(folder: newFolder("history"))
        let script = """
        #!/bin/sh
        case "$*" in "system df"*) echo '{"Images":[],"Volumes":[{"Name":"shop_pgdata","Size":"2GB","Links":"0"}],"BuildCache":[],"Containers":[]}' ;; esac
        """
        try script.write(toFile: folder + "/docker", atomically: true, encoding: .utf8); chmod(folder + "/docker", 0o755)
        let result = home.scan { $0.docker = DockerTool(unchecked: folder + "/docker") }
        var environment = home.environment; environment.docker = DockerTool(unchecked: folder + "/docker")
        _ = cleaner(result, environment, trash: TripwireTrash(), history: history).clean(result.items.filter { $0.category == .docker }, ledger: result.ledger)
        let entries = history.load().records.first?.entries ?? []
        t.equal(entries.map(\.status), [.deleted]); t.equal(entries.first?.path, nil); t.equal(entries.first?.category, .docker)
    }

    t.section("Putting back after a restart")

    t.test("everything goes back exactly as it was") {
        let c = cleaned()
        t.expect(manifest(c.home.path) != c.before, "nothing was moved")
        let after = c.history.apply(.putBack(only: nil), to: c.record)
        t.expect(status(after).allSatisfy { $0 == .putBack }, "\(after.entries.compactMap(\.problem))")
        t.equal(manifest(c.home.path), c.before, "after putting back")
        t.equal(c.history.load().records.first, after, "the change was saved")
    }

    t.test("one item can go back on its own") {
        let c = cleaned(), one = c.record.entries[0]
        let after = c.history.apply(.putBack(only: one.id), to: c.record)
        t.equal(after.restored.map(\.id), [one.id], "put back")
        t.equal(after.inTrash.count, c.record.entries.count - 1, "left in the Trash")
        t.expect(FileManager.default.fileExists(atPath: one.path!), "it isn't back")
        for other in after.inTrash { t.expect(!FileManager.default.fileExists(atPath: other.path!), "\(other.name) went back too") }
    }

    t.test("putting back never overwrites something new, and can be tried again") {
        let c = cleaned(only: [".npm/_cacache"]), path = c.record.entries[0].path!
        c.home.file(".npm/_cacache/new.txt", text: "new")
        let refused = c.history.apply(.putBack(only: nil), to: c.record)
        t.expect(refused.entries[0].problem != nil && refused.entries[0].isInTrash, "should have refused")
        t.equal(manifest(path).keys.sorted(), ["", "/new.txt"], "the new folder")
        rename(path, path + "-new")
        t.equal(status(c.history.apply(.putBack(only: nil), to: refused)), [.putBack], "second try")
    }

    t.test("something else with the same name in the Trash is never put back or deleted") {
        for action in [TrashAction.putBack(only: nil), .deleteForGood, .look] {
            let c = cleaned(only: [".npm/_cacache"]), there = place(c.record.entries[0])
            try FileManager.default.removeItem(atPath: there)  // the Trash was emptied, and then used again
            try FileManager.default.createDirectory(atPath: there, withIntermediateDirectories: true)
            try "someone else's".write(toFile: there + "/other.txt", atomically: true, encoding: .utf8)
            t.equal(status(c.history.apply(action, to: c.record)), [.deleted], "\(action)")
            t.expect(FileManager.default.fileExists(atPath: there + "/other.txt"), "\(action) touched it")
            t.expect(!FileManager.default.fileExists(atPath: c.record.entries[0].path!), "\(action) put it back")
        }
    }

    t.test("notices when the Trash was emptied, or things were put back, from Finder") {
        let c = cleaned(only: [".npm/_cacache", "shop-website/node_modules"])
        t.equal(c.record.entries.count, 2)
        try FileManager.default.removeItem(atPath: place(c.record.entries[0]))
        rename(place(c.record.entries[1]), c.record.entries[1].path!)
        t.equal(status(c.history.apply(.look, to: c.record)), [.deleted, .putBack])
    }

    t.test("things on a disk that isn't connected wait until it is") {
        let image = newFolder("image") + "/other.sparseimage", mount = newFolder("mount"), saved = newFolder("history")
        func attach() { shell("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", mount, image) }
        func detach() { shell("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount) }
        shell("/usr/bin/hdiutil", "create", "-quiet", "-size", "100m", "-fs", "APFS", "-volname", "HeadroomTest", "-type", "SPARSE", image)
        attach()
        let home = try SampleHome(at: mount + "/home")
        home.file(".npm/_cacache/data", megabytes: 5)
        let before = manifest(home.path), result = home.scan(), history = CleanHistory(folder: saved)
        let c = Cleaner(policy: result.policy, environment: home.environment, volumePath: mount, history: history, runningApps: { [] })
        t.equal(c.clean(result.items.filter(\.suggested), ledger: result.ledger).inTrash.count, 1, "moved")
        detach()
        for action in [TrashAction.look, .putBack(only: nil), .deleteForGood] {
            let away = history.apply(action, to: history.load().records[0])
            t.expect(away.inTrash.count == 1 && away.entries[0].problem != nil, "\(action) while it's away: \(status(away))")
        }
        attach(); defer { detach() }
        t.equal(status(history.apply(.putBack(only: nil), to: history.load().records[0])), [.putBack], "once it's back")
        t.equal(manifest(home.path), before, "after putting back")
    }

    t.section("Deleting for good after a restart")

    t.test("deletes that clean's things and nothing else in the Trash") {
        let c = cleaned()
        try "someone else's".write(toFile: c.trash.folder + "/already-here.txt", atomically: true, encoding: .utf8)
        let after = c.history.apply(.deleteForGood, to: c.record)
        t.expect(status(after).allSatisfy { $0 == .deleted }, "\(after.entries.compactMap(\.problem))")
        t.equal(try FileManager.default.contentsOfDirectory(atPath: c.trash.folder), ["already-here.txt"], "left in the Trash")
        t.equal(c.history.load().records.first?.deleted.count, after.entries.count, "saved as deleted")
    }

    t.test("a folder that's only partly deleted can't be put back as if it were whole") {
        for later in ["same session", "after a restart"] {
            let home = newSample(), result = home.scan(), trash = FolderTrash(folder: newFolder("trash")), history = CleanHistory(folder: newFolder("history"), trash: trash)
            let c = cleaner(result, home.environment, trash: trash, history: history)
            var report = c.clean(result.items.filter { $0.path!.hasSuffix(".npm/_cacache") }, ledger: result.ledger)
            // The files are inside a folder that can't be removed from a locked one, so they always go before it fails.
            let there = place(history.load().records[0].entries[0]), locked = there + "/content"
            try FileManager.default.createDirectory(atPath: locked + "/deep", withIntermediateDirectories: true)
            for name in ["a", "b"] { rename(locked + "/" + name, locked + "/deep/" + name) }
            t.expect(chflags(locked, UInt32(UF_IMMUTABLE)) == 0, "couldn't lock \(locked)")
            defer { chflags(locked, 0) }
            func attempt(_ action: TrashAction) -> CleanRecord {
                if later == "after a restart" { return history.apply(action, to: history.load().records[0]) }
                report = action == .deleteForGood ? c.emptyFromTrash(report) : c.putBack(report)
                return CleanRecord(report)!
            }
            let failed = attempt(.deleteForGood)
            t.expect(failed.inTrash.count == 1 && failed.entries[0].isPartlyDeleted && failed.entries[0].problem != nil, "\(later): \(failed.entries[0])")
            t.expect(!FileManager.default.fileExists(atPath: locked + "/deep/a"), "\(later): nothing was deleted, so this proves nothing")
            t.equal(history.load().records[0].entries[0].isPartlyDeleted, true, "\(later): saved")
            let refused = attempt(.putBack(only: nil))
            t.expect(refused.inTrash.count == 1 && !refused.entries[0].canBePutBack, "\(later): put back")
            t.expect(!FileManager.default.fileExists(atPath: refused.entries[0].path!), "\(later): put back an incomplete folder")
            chflags(locked, 0)
            t.equal(status(history.apply(.deleteForGood, to: history.load().records[0])), [.deleted], "\(later): deleting the rest")
        }
    }

    /// Changes where a saved clean says its only item is, identity and all, as another program could.
    func edit(_ c: (home: SampleHome, before: [String: String], trash: FolderTrash, history: CleanHistory, record: CleanRecord),
              trashed: String? = nil, original: String? = nil) throws -> CleanRecord {
        func json(_ path: String) -> String { path.replacingOccurrences(of: "/", with: "\\/") }
        let file = c.history.folder + "/\(c.record.id.uuidString).json", entry = c.record.entries[0]
        var text = try String(contentsOfFile: file, encoding: .utf8)
        if let trashed {
            var was = stat(), now = stat(); lstat(place(entry), &was); lstat(trashed, &now)
            text = text.replacingOccurrences(of: json(place(entry)), with: json(trashed)).replacingOccurrences(of: "\"inode\":\(was.st_ino)", with: "\"inode\":\(now.st_ino)")
        }
        if let original { text = text.replacingOccurrences(of: "\"path\":\"\(json(entry.path!))\"", with: "\"path\":\"\(json(original))\"") }
        try text.write(toFile: file, atomically: true, encoding: .utf8)
        let record = c.history.load().records[0]
        if let trashed { t.equal(place(record.entries[0]), trashed, "the test didn't edit the file") }
        if let original { t.equal(record.entries[0].path, original, "the test didn't edit the file") }
        return record
    }

    t.test("an edited history can't delete or move something that isn't in the Trash") {
        for action in [TrashAction.deleteForGood, .putBack(only: nil)] {
            let c = cleaned(only: [".npm/_cacache"]), thesis = c.home.path + "/Documents/thesis", before = manifest(thesis)
            let after = c.history.apply(action, to: try edit(c, trashed: thesis))
            t.expect(after.entries[0].problem != nil && after.inTrash.count == 1, "\(action): \(after.entries[0].status)")
            t.equal(manifest(thesis), before, "\(action): the folder")
            t.expect(!FileManager.default.fileExists(atPath: c.record.entries[0].path!), "\(action): moved it")
        }
    }

    t.test("an edited history can't put something in a protected location") {
        let agent = NSHomeDirectory() + "/.ssh/headroom-test-\(getpid())", c = cleaned(only: [".npm/_cacache"])
        // The same folder by its number, which no list of names can recognise.
        var folder = stat(); stat(c.home.path + "/Documents", &folder)
        let numbered = "/.vol/\(folder.st_dev)/\(folder.st_ino)/headroom-test"
        t.expect(FileManager.default.fileExists(atPath: (numbered as NSString).deletingLastPathComponent), "folders can't be found by number here")
        for target in [agent, "/Library/headroom-test", c.home.path + "/Documents/../headroom-test", "relative/headroom-test", numbered] {
            let after = CleanHistory(folder: newFolder("other"), trash: c.trash).apply(.putBack(only: nil), to: try edit(c, original: target))
            t.expect(after.inTrash.count == 1 && after.entries[0].problem != nil, "\(target): \(after.entries[0].status)")
            t.expect(!FileManager.default.fileExists(atPath: target), "\(target) was made")
            try c.history.save(c.record)
        }
    }

    t.test("deleting keeps to the folder that was checked, and to the item it was asked for") {
        let place = newFolder("pinned"), files = FileManager.default
        for folder in ["trash/old", "private/old"] {
            try files.createDirectory(atPath: place + "/" + folder, withIntermediateDirectories: true)
            try "x".write(toFile: place + "/" + folder + "/file.txt", atomically: true, encoding: .utf8)
        }
        try files.createSymbolicLink(atPath: place + "/trash/old/link", withDestinationPath: place + "/private")
        let trash = try OpenFolder.open(place + "/trash").get(), old = FileIdentity.current(place + "/trash/old")!.identity
        // Another program puts a link in the folder's place after it was checked.
        try files.moveItem(atPath: place + "/trash", toPath: place + "/moved")
        try files.createSymbolicLink(atPath: place + "/trash", withDestinationPath: place + "/private")
        var deleted: Int64 = 0
        t.equal(cd_delete(trash.descriptor, "old", old.device, old.inode + 1, &deleted), ESTALE, "another item")
        t.expect(files.fileExists(atPath: place + "/moved/old/file.txt"), "it deleted an item it wasn't asked for")
        t.equal(cd_delete(trash.descriptor, "old", old.device, old.inode, &deleted), 0)
        t.equal(deleted, 3, "the folder, a file and a link")
        t.expect(!files.fileExists(atPath: place + "/moved/old"), "the checked item should be gone")
        t.expect(files.fileExists(atPath: place + "/private/old/file.txt"), "it followed a link")
        t.expect((try? OpenFolder.open(place + "/trash").get()) == nil, "it opened a folder through a link")
    }

    t.test("a folder that couldn't be deleted at all can still be put back") {
        let c = cleaned(only: [".npm/_cacache"]), locked = place(c.record.entries[0])
        // Locked in Finder, so nothing in it can be deleted.
        func lock(_ on: Bool) { for path in FileManager.default.enumerator(atPath: locked)!.map({ locked + "/\($0)" }) + [locked] { chflags(path, on ? UInt32(UF_IMMUTABLE) : 0) } }
        lock(true)
        let failed = c.history.apply(.deleteForGood, to: c.record)
        lock(false)
        t.expect(failed.entries[0].problem != nil, "said nothing"); t.equal(failed.entries[0].canBePutBack, true, "can be put back")
        t.equal(status(c.history.apply(.putBack(only: nil), to: c.history.load().records[0])), [.putBack])
        t.equal(manifest(c.home.path), c.before, "files")
    }

    t.test("big, deep and read-only folders are deleted completely") {
        let place = newFolder("deep"), trash = try OpenFolder.open(place).get(), files = FileManager.default
        try files.createDirectory(atPath: place + "/old/" + Array(repeating: "d", count: 300).joined(separator: "/"), withIntermediateDirectories: true)
        try files.createDirectory(atPath: place + "/old/many", withIntermediateDirectories: true)
        for i in 0..<3000 { files.createFile(atPath: place + "/old/many/a-file-with-a-longer-name-\(i)", contents: nil) }
        chmod(place + "/old/many", 0o555); chmod(place + "/old/d/d", 0o000)
        let old = FileIdentity.current(place + "/old")!.identity
        var limit = rlimit(); getrlimit(RLIMIT_NOFILE, &limit)
        var small = limit; small.rlim_cur = 256; setrlimit(RLIMIT_NOFILE, &small)  // what an app starts with
        defer { setrlimit(RLIMIT_NOFILE, &limit) }
        var deleted: Int64 = 0
        t.equal(cd_delete(trash.descriptor, "old", old.device, old.inode, &deleted), 0)
        t.equal(deleted, 3302, "files and folders")
        t.expect(!files.fileExists(atPath: place + "/old"), "something was left")
    }

    t.test("only real Trash folders count as the Trash") {
        let trash = SystemTrash(), home = NSHomeDirectory(), me = getuid()
        t.expect(trash.holds(home + "/.Trash/node_modules"), "your Trash should count")
        for path in [home + "/.Trash", home + "/.Trash/", home + "/.Trash/../Documents", home + "/.Trash/a/b", home + "/Documents", "/", "", ".Trash/a"] {
            t.expect(!trash.holds(path), "\(path) shouldn't count")
        }
        // A folder that's only named like another disk's Trash, and a link in place of one.
        let place = newFolder("disk"), documents = newFolder("documents")
        try FileManager.default.createDirectory(atPath: place + "/.Trashes/\(me)", withIntermediateDirectories: true)
        t.expect(!trash.holds(place + "/.Trashes/\(me)/old.zip"), "it isn't at the top of a disk")
        try FileManager.default.createDirectory(atPath: place + "/two/.Trashes", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: place + "/two/.Trashes/\(me)", withDestinationPath: documents)
        t.expect(!trash.holds(place + "/two/.Trashes/\(me)/old.zip"), "it's a link")
    }

    t.test("nothing is put back or deleted through a link in place of a disk's Trash") {
        let image = newFolder("image") + "/links.sparseimage", mount = newFolder("mount"), me = getuid()
        shell("/usr/bin/hdiutil", "create", "-quiet", "-size", "50m", "-fs", "APFS", "-volname", "HeadroomTest", "-type", "SPARSE", image)
        shell("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", mount, image)
        defer { shell("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount) }
        let files = FileManager.default, trash = SystemTrash()
        try files.createDirectory(atPath: mount + "/Private", withIntermediateDirectories: true)
        try "x".write(toFile: mount + "/Private/diary.txt", atomically: true, encoding: .utf8)
        try files.createDirectory(atPath: mount + "/.Trashes/\(me)", withIntermediateDirectories: true)
        t.expect(trash.holds(mount + "/.Trashes/\(me)/diary.txt"), "the disk's own Trash should count")
        try files.removeItem(atPath: mount + "/.Trashes/\(me)")
        try files.createSymbolicLink(atPath: mount + "/.Trashes/\(me)", withDestinationPath: mount + "/Private")
        t.expect(!trash.holds(mount + "/.Trashes/\(me)/diary.txt"), "it leads to another folder")
    }

    t.section("The saved files")

    t.test("a damaged file, or one from a newer version, doesn't hide the others") {
        let c = cleaned(only: [".npm/_cacache"])
        let good = c.history.folder + "/\(c.record.id.uuidString).json"
        try "{ not json".write(toFile: c.history.folder + "/\(UUID().uuidString).json", atomically: true, encoding: .utf8)
        let newer = UUID()
        try String(contentsOfFile: good, encoding: .utf8).replacingOccurrences(of: "\"version\":1", with: "\"version\":2")
            .replacingOccurrences(of: c.record.id.uuidString, with: newer.uuidString)
            .write(toFile: c.history.folder + "/\(newer.uuidString).json", atomically: true, encoding: .utf8)
        try "notes".write(toFile: c.history.folder + "/mine.txt", atomically: true, encoding: .utf8)
        let loaded = c.history.load()
        t.equal(loaded.records, [c.record]); t.equal(loaded.unreadable, 2, "unreadable")
        try c.history.clear()
        t.equal(try FileManager.default.contentsOfDirectory(atPath: c.history.folder), ["mine.txt"], "clearing left")
        t.expect(FileManager.default.fileExists(atPath: place(c.record.entries[0])), "clearing the list deleted what was in the Trash")
    }

    t.test("cleans saved by this version can still be read later") {
        let folder = newFolder("history"), id = "0B0E6A4C-6B0B-4E0B-9C57-0C1D2E3F4A5B"
        // Don't change this text to make the test pass. It's what's on people's disks.
        try """
        {"version":1,"id":"\(id)","date":788918400,"expected":172000000,"entries":[
        {"id":"/Users/me/.npm/_cacache","name":"npm cache","path":"/Users/me/.npm/_cacache","onDisk":15000000,"frees":15000000,"category":"packages","isPartlyDeleted":false,
         "status":{"trashed":{"at":"/Users/me/.Trash/_cacache"}},"lasting":{"volume":"11111111-2222-3333-4444-555555555555","inode":1234567}},
        {"id":"docker-volume:db","name":"db","onDisk":2000000,"frees":2000000,"category":"docker","isPartlyDeleted":false,"status":{"deleted":{}}},
        {"id":"/Users/me/b","name":"b","path":"/Users/me/b","onDisk":9,"frees":1,"category":"something-new","isPartlyDeleted":true,"status":{"putBack":{}}}]}
        """.write(toFile: folder + "/\(id).json", atomically: true, encoding: .utf8)
        let loaded = CleanHistory(folder: folder).load()
        t.equal(loaded.unreadable, 0, "unreadable")
        t.equal(loaded.records.first?.entries.map(\.status), [.trashed(at: "/Users/me/.Trash/_cacache"), .deleted, .putBack])
        t.equal(loaded.records.first?.entries.map(\.category), [.packages, .docker, nil])
        t.equal(loaded.records.first?.expected, 172_000_000)
    }

    t.test("Headroom never offers its own history") {
        let home = newSample(filled: false)
        home.file("Library/Application Support/local.headroom.app/History/big.json", megabytes: 60)
        let result = home.scan(), path = home.path + "/Library/Application Support/local.headroom.app"
        t.equal(result.items.filter { $0.path?.hasPrefix(path) == true && $0.isSelectable }.map(\.path), [], "offered")
        for item in [forced(path), forced(path + "/History")] {
            let report = cleaner(result, home.environment, trash: TripwireTrash()).clean([item], ledger: result.ledger)
            t.expect(report.problems.first.map { if case .skipped = $0.status { true } else { false } } == true, "\(item.name) wasn't refused")
        }
    }
}
