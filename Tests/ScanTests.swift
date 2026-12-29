import Foundation
import HeadroomCore

func scanTests() {
    t.section("Scanning")

    func find(_ result: ScanResult, _ suffix: String) -> CleanItem? { result.items.first { $0.path?.hasSuffix(suffix) == true } }

    t.test("scanning doesn't change a single file") {
        let home = newSample(), before = manifest(home.path)
        _ = home.scan()
        t.equal(manifest(home.path), before)
    }

    t.test("folder and item sizes match du") {
        let home = newSample(), result = home.scan()
        t.expect(abs(result.measured / 1024 - du(home.path)) <= 8, "measured \(result.measured / 1024) KB, du says \(du(home.path)) KB")
        for item in result.items { t.expect(abs(item.onDisk / 1024 - du(item.path!)) <= 4, "\(item.name): \(item.onDisk / 1024) KB, du says \(du(item.path!)) KB") }
    }

    t.test("finds each kind of clutter and says who it belongs to") {
        let result = newSample().scan()
        for (suffix, category, owner) in [
            ("shop-website/node_modules", Category.projects, "shop-website"), ("shop-website/.next", .projects, "shop-website"), ("analysis/.venv", .projects, "analysis"),
            (".npm/_cacache", .packages, "npm"), ("Caches/Homebrew", .packages, "Homebrew"), ("node/v18.0.0", .toolchains, "nvm"),
            ("DerivedData/Weather-abcdef", .xcode, "Xcode"), ("Caches/com.tinyspeck.slackmacgap", .appCaches, "Slack"), ("Slack/Code Cache", .appCaches, "Slack"),
            ("Logs/Slack", .logs, "Slack"), ("Application Support/com.oldapp.Painter", .leftovers, "Painter"), ("Caches/com.oldapp.Painter", .leftovers, "Painter"),
            ("Downloads/old-installer.dmg", .downloads, "You"), ("Movies/holiday.mov", .largeFiles, "~/Movies"),
        ] {
            let item = find(result, suffix)
            t.equal(item?.category, category, suffix); t.equal(item?.owner.name, owner, suffix)
            t.expect(item?.what.isEmpty == false && item?.consequenceDetail.isEmpty == false, "\(suffix) isn't explained")
        }
    }

    t.test("only safe, replaceable things are selected by default") {
        let result = newSample().scan()
        for yes in ["shop-website/node_modules", "shop-website/.next", ".npm/_cacache", "Caches/Homebrew", "DerivedData/Weather-abcdef", "Caches/com.google.Chrome", "analysis/.venv"] {
            t.equal(find(result, yes)?.suggested, true, yes)
        }
        for no in ["current-work/node_modules", "no-lockfile/node_modules", ".m2/repository", "node/v18.0.0", "Archives/2024-01-05", "Caches/mystery-tool",
                   "Application Support/com.oldapp.Painter", "Downloads/old-installer.dmg", "Movies/holiday.mov", "Logs/Slack"] {
            t.equal(find(result, no)?.suggested, false, no)
            t.expect(find(result, no)?.note != nil || find(result, no)?.consequence == .gone, "\(no) doesn't say why")
        }
    }

    t.test("says so when it can't tell") {
        let item = find(newSample().scan(), "Caches/mystery-tool")
        t.equal(item?.owner.name, "Can't tell"); t.equal(item?.consequence, .unknown)
    }

    t.test("lookalikes and personal data aren't listed at all") {
        let home = newSample(), result = home.scan()
        for hidden in ["not-javascript/node_modules", "analysis/env", "Library/Mail", "Library/Keychains", "Photos Library.photoslibrary", "OldPlugin", "tax-2023.pdf", "just-arrived.zip", "Documents/thesis"] {
            t.expect(find(result, hidden) == nil, "\(hidden) was listed")
        }
        t.expect(find(result, "node/v20.0.0")?.isSelectable == false, "the default Node version can be selected")
    }

    t.test("dependencies a project keeps in Git aren't selected") {
        let home = newSample(filled: false)
        for (name, commits) in [("commits-them", true), ("ignores-them", false)] {
            let p = "Projects/" + name
            home.file(p + "/package.json", text: "{}"); home.file(p + "/package-lock.json", text: "{}")
            home.file(p + "/node_modules/dep/index.js", megabytes: 1.5)
            if !commits { home.file(p + "/.gitignore", text: "node_modules\n") }
            shell("/usr/bin/git", "-C", home.path + "/" + p, "init", "-q")
            shell("/usr/bin/git", "-C", home.path + "/" + p, "add", "-A")
            shell("/usr/bin/git", "-C", home.path + "/" + p, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "x")
            home.touch(p + "/.git/logs/HEAD", home.old)
        }
        let result = home.scan()
        t.equal(find(result, "ignores-them/node_modules")?.suggested, true, "ignored by Git")
        t.equal(find(result, "commits-them/node_modules")?.suggested, false, "kept in Git")
        t.equal(find(result, "commits-them/node_modules")?.consequence, .gone)
    }

    t.test("a recent commit counts as working on the project") {
        let home = newSample(filled: false)
        home.file("Projects/a/package.json", text: "{}"); home.file("Projects/a/package-lock.json", text: "{}")
        home.file("Projects/a/node_modules/x.js", megabytes: 1.5); home.file("Projects/a/.git/logs/HEAD", date: home.recent)
        t.equal(find(home.scan(), "a/node_modules")?.suggested, false)
    }

    t.test("large files go by when they were last opened, and say when that isn't recorded") {
        let home = newSample(), film = home.path + "/Movies/holiday.mov"
        t.equal(find(home.scan(), "holiday.mov")?.lastUsed.basis, .notRecorded)
        t.expect(find(home.scan { $0.lastOpened = { $0 == film ? Date() : nil } }, "holiday.mov") == nil, "listed although opened today")
        t.equal(find(home.scan { $0.lastOpened = { _ in Date(timeIntervalSinceNow: -190 * 86_400) } }, "holiday.mov")?.lastUsed.basis, .opened)
        t.equal(find(home.scan { $0.lastOpened = { _ in Date(timeIntervalSinceNow: -300 * 86_400) } }, "holiday.mov")?.lastUsed.basis, .written, "written to since it was opened")
    }

    t.test("a folder it isn't allowed to read is reported, not skipped silently") {
        let home = newSample()
        home.file("Locked/secret.bin", megabytes: 1); chmod(home.path + "/Locked", 0)
        defer { chmod(home.path + "/Locked", 0o700) }
        t.expect(home.scan().unseen.contains { $0.path == home.path + "/Locked" }, "not reported")
    }

    t.test("a plain folder can be scanned on its own") {
        let home = newSample(), projects = home.path + "/Projects"
        let result = Scan(scope: .folder(projects), environment: home.environment).run()
        t.expect(result.items.count >= 7 && result.items.allSatisfy { $0.path!.hasPrefix(projects + "/") }, "\(result.items.count) items")
    }

    t.section("Space figures")

    t.test("clones only count as freed when every copy goes") {
        let home = newSample(), result = home.scan()
        let one = find(result, "twins/one/node_modules")!, two = find(result, "twins/two/node_modules")!
        t.expect(one.onDisk > 5_900_000 && two.onDisk > 5_900_000, "both look like 6 MB")
        t.expect(one.frees < 100_000 && two.frees < 100_000, "alone they free \(one.frees) and \(two.frees)")
        t.expect(one.sharesStorage, "it should say the storage is shared")
        let both = result.ledger.frees([one, two])
        t.expect((5_900_000...6_100_000).contains(both), "together they free \(both)")
    }

    t.test("hard links count once, and only as freed when the last one goes") {
        let home = newSample(filled: false)
        home.file(".npm/_cacache/a", megabytes: 4)
        home.file("Projects/keep/readme.txt")
        link(home.path + "/.npm/_cacache/a", home.path + "/.npm/_cacache/b")
        t.expect((3_900_000...4_200_000).contains(find(home.scan(), "_cacache")!.frees), "both links inside")
        link(home.path + "/.npm/_cacache/a", home.path + "/Projects/keep/a")
        let item = find(home.scan(), "_cacache")!
        t.expect(item.frees < 100_000, "a link outside keeps the file, but it claims \(item.frees)")
        t.expect((3_900_000...4_200_000).contains(item.onDisk), "size \(item.onDisk)")
    }

    t.test("an item inside another selected item isn't counted twice") {
        let home = newSample(), result = home.scan()
        let inner = find(result, "shop-website/node_modules")!
        var outer = inner; outer.id = home.path + "/Projects"; outer.path = outer.id
        t.equal(ShareLedger.withoutNested([inner, outer]).map(\.id), [outer.id])
    }

    t.test("stopping a scan returns promptly") {
        let home = newSample(), scan = Scan(scope: .folder(home.path), environment: home.environment)
        scan.stop()
        let started = Date(), result = scan.run()
        t.expect(result.wasStopped && Date().timeIntervalSince(started) < 5, "took \(Date().timeIntervalSince(started))s")
    }
}
