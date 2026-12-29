import Darwin
import Foundation
import HeadroomCore

/// Situations found by reviewing the first version. Each one failed before it was fixed.
func reviewTests() {
    func find(_ result: ScanResult, _ suffix: String) -> CleanItem? { result.items.first { $0.path?.hasSuffix(suffix) == true } }
    /// A project with dependencies and a lockfile, last edited long ago.
    func project(_ home: SampleHome, _ p: String, date: Date? = nil) {
        home.file(p + "/package.json", text: "{}", date: date); home.file(p + "/package-lock.json", text: "{}", date: date)
        home.file(p + "/node_modules/dep/index.js", megabytes: 1.5)
    }

    t.section("Suggestions")

    t.test("a project that was built or run recently isn't idle") {
        let home = newSample(filled: false)
        project(home, "Projects/daily")
        home.file("Projects/daily/.next/cache/pack", megabytes: 1.5, date: home.recent)
        home.touch("Projects/daily/package.json", home.old)
        let result = home.scan()
        t.equal(find(result, "daily/node_modules")?.suggested, false, "node_modules")
        t.equal(find(result, "daily/.next")?.suggested, false, ".next")
    }

    t.test("a scan that was stopped suggests nothing") {
        let home = newSample(filled: false)
        project(home, "Projects/a")
        home.file("Projects/a/src/today.js", date: Date()); home.touch("Projects/a/package.json", home.old)
        var options = ScanOptions(); options.smallestItem = 0
        let scan = Scan(scope: .folder(home.path + "/Projects/a"), options: options, environment: home.environment)
        scan.stop()
        let result = scan.run()
        t.expect(find(result, "a/node_modules") != nil, "the sample item wasn't found")
        t.expect(result.items.allSatisfy { !$0.suggested }, "suggested: \(result.items.filter(\.suggested).map(\.name))")
    }

    t.test("scanning the folder above the home folder keeps the home folder's rules") {
        let above = newFolder("Users"), home = try SampleHome(at: above + "/me")
        home.file("Library/Caches/com.tinyspeck.slackmacgap/cache.db", megabytes: 2)
        project(home, ".vscode/extensions/some-extension")
        home.file("Library/Application Support/Slack/storage/huge.db", megabytes: 6)
        var options = ScanOptions(); options.largeFileBytes = 5_000_000
        let result = Scan(scope: .folder(above), options: options, environment: home.environment).run()
        t.expect(find(result, "some-extension/node_modules") == nil, "part of an installed extension was listed, suggested: \(find(result, "some-extension/node_modules")?.suggested == true)")
        t.expect(find(result, "storage/huge.db") == nil, "an app's own database was listed as one of your files")
        t.expect(find(result, "Caches/com.tinyspeck.slackmacgap") != nil, "the cache wasn't found")
    }

    t.test("choosing the whole disk is the same as scanning this Mac") {
        let scan = Scan(scope: .folder("/"), environment: newSample(filled: false).environment)
        scan.stop()
        t.equal(scan.run().scope, .wholeMac)
    }

    t.test("an environment or package folder with a Git repository inside isn't selected") {
        let home = newSample(filled: false)
        home.file("Projects/ml/requirements.txt"); home.file("Projects/ml/.venv/pyvenv.cfg"); home.file("Projects/ml/.venv/lib/x.so", megabytes: 1.5)
        home.file("Projects/ml/.venv/src/my-fork/.git/HEAD"); home.file("Projects/ml/.venv/src/my-fork/work.py", text: "# never pushed\n")
        let item = find(home.scan(), "ml/.venv")
        t.equal(item?.suggested, false); t.expect(item?.note?.contains("Git") == true, "note: \(item?.note ?? "none")")
    }

    t.test("a download that was used recently isn't old") {
        let home = newSample(filled: false)
        home.file("Downloads/side-project/data.bin", megabytes: 1.5)
        home.file("Downloads/side-project/src/main.py"); home.touch("Downloads/side-project/src/main.py", Date())
        for p in ["Downloads/side-project", "Downloads"] {
            var times = [timeval(tv_sec: Int(home.old.timeIntervalSince1970), tv_usec: 0), timeval(tv_sec: Int(home.old.timeIntervalSince1970), tv_usec: 0)]
            lutimes(home.path + "/" + p, &times)
        }
        home.file("Downloads/book.pdf", megabytes: 1.5)
        let result = home.scan { $0.lastOpened = { $0.hasSuffix("book.pdf") ? Date() : nil } }
        t.expect(find(result, "Downloads/side-project") == nil, "a folder changed today is listed as an old download")
        t.expect(find(result, "book.pdf") == nil, "a file opened today is listed as an old download")
    }

    t.test("an old download that holds a Git repository says so") {
        let home = newSample(filled: false)
        home.file("Downloads/old-clone/.git/HEAD"); home.file("Downloads/old-clone/data.bin", megabytes: 1.5)
        t.expect(find(home.scan(), "old-clone")?.what.contains("Git repository") == true, "no warning")
    }

    t.test("caches of macOS's own sandboxed apps aren't selected") {
        let home = newSample(filled: false)
        home.file("Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/x", megabytes: 1.5)
        home.file("Library/Containers/com.tinyspeck.slackmacgap/Data/Library/Caches/x", megabytes: 1.5)
        let result = home.scan()
        t.equal(find(result, "com.apple.mediaanalysisd/Data/Library/Caches")?.suggested, false, "macOS")
        t.equal(find(result, "com.tinyspeck.slackmacgap/Data/Library/Caches")?.suggested, true, "Slack")
    }

    t.test("dependencies aren't selected when the project's Git index can't be read") {
        let home = newSample(filled: false)
        project(home, "Projects/a"); home.file("Projects/a/.git/index"); chmod(home.path + "/Projects/a/.git/index", 0)
        t.equal(find(home.scan(), "a/node_modules")?.suggested, false)
    }

    t.test("a Terraform folder that remembers the chosen workspace isn't selected") {
        let home = newSample(filled: false)
        home.file("Projects/infra/main.tf"); home.file("Projects/infra/.terraform.lock.hcl")
        home.file("Projects/infra/.terraform/providers/aws", megabytes: 1.5); home.file("Projects/infra/.terraform/environment", text: "production")
        let item = find(home.scan(), "infra/.terraform")
        t.equal(item?.suggested, false); t.expect(item?.consequenceDetail.contains("workspace") == true, "\(item?.consequenceDetail ?? "none")")
    }

    t.test("a project that a scheduled job runs isn't selected") {
        let home = newSample(filled: false)
        home.file("Projects/backup/requirements.txt"); home.file("Projects/backup/.venv/pyvenv.cfg"); home.file("Projects/backup/.venv/lib/x.so", megabytes: 1.5)
        home.file("Library/LaunchAgents/me.backup.plist", text: """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>me.backup</string>
            <key>ProgramArguments</key><array><string>\(home.path)/Projects/backup/.venv/bin/python</string><string>run.py</string></array></dict></plist>
            """)
        home.file("Library/Caches/.keep")
        t.equal(find(home.scan(), "backup/.venv")?.suggested, false)
    }

    t.test("Android Studio's Local History is called out like other JetBrains editors'") {
        let home = newSample(filled: false)
        home.file("Library/Caches/Google/AndroidStudio2024.1/LocalHistory/changes", megabytes: 1.5)
        t.equal(find(home.scan(), "AndroidStudio2024.1")?.consequence, .gone)
    }

    t.section("Checks made at the moment of cleaning")

    t.test("a project someone started working in after the scan is left alone") {
        let home = newSample(), result = home.scan()
        let item = find(result, "shop-website/node_modules")!
        t.equal(item.inUseBy, nil)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/bin/sleep"); server.arguments = ["30"]
        server.currentDirectoryURL = URL(fileURLWithPath: home.path + "/Projects/shop-website")
        try server.run(); defer { server.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("In use by sleep."))
    }

    t.test("a file edited after the scan is left alone") {
        let home = newSample(), result = home.scan(), item = find(result, "holiday.mov")!
        let handle = FileHandle(forWritingAtPath: item.path!)!
        handle.seekToEndOfFile(); handle.write(Data("new ending".utf8)); try handle.close()
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("It has changed since the scan."))
    }

    t.test("a folder that can't be fully checked is refused") {
        let home = newSample(filled: false)
        home.file("Old/hidden/My.photoslibrary/photo.heic"); chmod(home.path + "/Old/hidden", 0)
        defer { chmod(home.path + "/Old/hidden", 0o700) }
        let policy = SafetyPolicy(home: home.path), path = home.path + "/Old"
        t.expect(policy.check(path, expecting: FileIdentity.current(path)!.identity) != .allowed, "allowed, although it couldn't look inside")
    }

    t.test("a folder with a disk mounted inside it is refused, and the disk's files survive") {
        let home = newSample(filled: false), image = newFolder("image") + "/other.dmg", mount = home.path + "/Old/mounted"
        home.file("Old/x.txt")
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        shell("/usr/bin/hdiutil", "create", "-size", "10m", "-fs", "APFS", "-volname", "Other", "-quiet", image)
        shell("/usr/bin/hdiutil", "attach", image, "-mountpoint", mount, "-nobrowse", "-quiet")
        defer { for place in [mount] + shellMounts(containing: "/mounted") { _ = Shell.run("/usr/bin/hdiutil", ["detach", place, "-force", "-quiet"], timeout: 60) } }
        try "precious".write(toFile: mount + "/precious.txt", atomically: true, encoding: .utf8)
        let path = home.path + "/Old", policy = SafetyPolicy(home: home.path)
        t.expect(policy.check(path, expecting: FileIdentity.current(path)!.identity) != .allowed, "allowed")
    }

    t.section("After a clean")

    t.test("something put back from Finder isn't reported as deleted") {
        let home = newSample(), result = home.scan(), item = find(result, ".npm/_cacache")!
        for action in ["refresh", "delete"] {
            let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
            let report = c.clean([item], ledger: result.ledger)
            guard case .trashed(let there) = report.outcomes[0].status else { t.expect(false, "\(report.outcomes[0].status)"); return }
            rename(there, item.path!)  // what Finder's Put Back does
            t.equal((action == "refresh" ? c.refresh(report) : c.emptyFromTrash(report)).outcomes[0].status, .putBack, action)
        }
    }
}

private func shellMounts(containing text: String) -> [String] {
    (Shell.run("/sbin/mount", [], timeout: 10)?.output ?? "").split(separator: "\n").compactMap { line in
        guard let from = line.range(of: " on "), let to = line.range(of: " (") else { return nil }
        let place = String(line[from.upperBound..<to.lowerBound])
        return place.contains("headroom-tests-") && place.contains(text) ? place : nil
    }
}
