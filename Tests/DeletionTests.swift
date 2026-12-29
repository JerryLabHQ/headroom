import Foundation
import HeadroomCore

func deletionTests() {
    t.section("Only selected items are removed")

    t.test("cleaning two items removes exactly those two and nothing else") {
        let home = newSample(), trash = FolderTrash(folder: newFolder("trash"))
        let result = home.scan()
        let chosen = result.items.filter { ["Projects/shop-website/node_modules", ".npm/_cacache"].contains(String($0.path!.dropFirst(home.path.count + 1))) }
        t.equal(chosen.count, 2, "items found")
        let before = manifest(home.path)
        let report = cleaner(result, home.environment, trash: trash).clean(chosen, ledger: result.ledger)
        let after = manifest(home.path)
        t.equal(report.inTrash.count, 2, "items moved")
        let gone = Set(before.keys).subtracting(after.keys)
        let expected = Set(before.keys.filter { p in chosen.contains { (home.path + p) == $0.path! || (home.path + p).hasPrefix($0.path! + "/") } })
        t.equal(gone, expected, "removed paths")
        t.expect(gone.count > 4, "the sample should have had something to remove")
        t.expect(after.allSatisfy { before[$0.key] == $0.value }, "something that wasn't selected changed")
    }

    t.test("cleaning nothing changes nothing") {
        let home = newSample()
        let result = home.scan(), before = manifest(home.path)
        _ = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([], ledger: result.ledger)
        t.equal(manifest(home.path), before)
    }

    t.test("everything selected by default can be rebuilt or downloaded, and no personal file is touched") {
        let home = newSample()
        let result = home.scan(), before = manifest(home.path)
        let chosen = result.items.filter(\.suggested)
        t.expect(chosen.count >= 6, "only \(chosen.count) selected by default")
        t.expect(chosen.allSatisfy { $0.consequence.isReplaceable && !$0.removal.isPermanent && $0.inUseBy == nil }, "an unsafe default")
        _ = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean(chosen, ledger: result.ledger)
        let after = manifest(home.path)
        for personal in ["/Documents", "/Downloads", "/Movies", "/Pictures", "/Library/Mail", "/Library/Messages", "/Library/Keychains", "/.ssh", "/Projects/current-work", "/Projects/shop-website/src"] {
            for (path, value) in before where path.hasPrefix(personal) { t.equal(after[path], value, path) }
        }
    }

    t.test("an item replaced after the scan is left alone") {
        let home = newSample(), result = home.scan()
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        rename(item.path!, item.path! + "-moved")
        home.file(".npm/_cacache/something-new.txt", text: "put here after the scan")
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("It was replaced by something else after the scan."))
        t.expect(FileManager.default.fileExists(atPath: item.path! + "/something-new.txt"), "the new file was removed")
    }

    t.test("something a program has open is skipped, even if it was free when scanned") {
        let home = newSample(), result = home.scan()
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        t.equal(item.inUseBy, nil)
        let tail = Process()
        tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail"); tail.arguments = ["-f", item.path! + "/content/a"]
        tail.standardOutput = FileHandle.nullDevice
        try tail.run(); defer { tail.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("In use by tail."))
        t.equal(home.scan().items.first { $0.id == item.id }?.inUseBy, "tail", "a new scan shows it as in use")
        t.equal(home.scan().items.first { $0.id == item.id }?.suggested, false, "and doesn't select it")
    }

    t.test("an app's cache is skipped while the app is open") {
        let home = newSample(), slack = "com.tinyspeck.slackmacgap"
        let result = home.scan()
        let item = result.items.first { $0.path!.hasSuffix("Caches/" + slack) }!
        t.equal(item.suggested, true, "selected while Slack is closed")
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")), running: [slack]).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("Slack is open."))
        let whileOpen = home.scan { $0.runningApps = [slack] }.items.first { $0.id == item.id }
        t.equal(whileOpen?.isSelectable, false, "can't be selected while Slack is open")
    }

    t.test("trashed items can be put back exactly as they were") {
        let home = newSample(), result = home.scan(), before = manifest(home.path)
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
        let report = c.clean(result.items.filter(\.suggested), ledger: result.ledger)
        t.expect(manifest(home.path) != before, "nothing was moved")
        let restored = c.putBack(report)
        t.expect(restored.outcomes.allSatisfy { $0.status == .putBack }, "not everything went back")
        t.equal(manifest(home.path), before, "after putting back")
    }

    t.test("putting back never overwrites something new") {
        let home = newSample(), result = home.scan()
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        let report = c.clean([item], ledger: result.ledger)
        home.file(".npm/_cacache/new.txt", text: "new")
        let restored = c.putBack(report)
        t.expect(restored.outcomes[0].problem != nil && restored.inTrash.count == 1, "should have refused and stayed in the Trash")
        t.expect(FileManager.default.fileExists(atPath: item.path! + "/new.txt"), "the new folder was overwritten")
    }

    t.test("putting back doesn't follow a link planted where the folder was") {
        let home = newSample(), result = home.scan(), elsewhere = newFolder("elsewhere")
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        let report = c.clean([item], ledger: result.ledger)
        try FileManager.default.moveItem(atPath: home.path + "/.npm", toPath: home.path + "/.npm-old")
        try FileManager.default.createSymbolicLink(atPath: home.path + "/.npm", withDestinationPath: elsewhere)
        let restored = c.putBack(report)
        t.expect(restored.outcomes[0].problem != nil && restored.inTrash.count == 1, "should have refused, got \(restored.outcomes[0].status)")
        t.equal(try FileManager.default.contentsOfDirectory(atPath: elsewhere), [], "moved through the link")
    }

    t.test("deleting for good removes only this clean's items from the Trash") {
        let home = newSample(), folder = newFolder("trash"), result = home.scan()
        try "someone else's".write(toFile: folder + "/already-here.txt", atomically: true, encoding: .utf8)
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: folder))
        let done = c.emptyFromTrash(c.clean(result.items.filter(\.suggested), ledger: result.ledger))
        t.expect(done.outcomes.allSatisfy { $0.status == .deleted }, "\(done.problems.map(\.status))")
        t.equal(try FileManager.default.contentsOfDirectory(atPath: folder), ["already-here.txt"], "left in the Trash")
    }

    t.section("Links to files elsewhere aren't followed")

    t.test("a link inside a removed folder doesn't take its target with it") {
        let home = newSample(), result = home.scan()
        let thesis = home.path + "/Documents/thesis", before = manifest(thesis)
        let item = result.items.first { $0.path!.hasSuffix("shop-website/node_modules") }!
        t.equal(manifest(item.path!)["/linked-package"], "link to " + thesis, "the sample has a link out of the folder")
        let c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
        let report = c.clean([item], ledger: result.ledger)
        t.equal(manifest(thesis), before, "after moving to the Trash")
        let emptied = c.emptyFromTrash(report)
        t.equal(emptied.deleted.count, 1)
        t.equal(manifest(thesis), before, "after deleting for good")
    }

    t.test("the scan doesn't count what a link points to") {
        let home = newSample(filled: false), outside = newFolder("outside")
        let other = try SampleHome(at: outside); other.file("huge.bin", megabytes: 20)
        home.file("Projects/a/package.json", text: "{}"); home.file("Projects/a/package-lock.json", text: "{}")
        home.file("Projects/a/node_modules/x.js", megabytes: 1.5)
        home.link("Projects/a/node_modules/huge", to: outside); home.link("Projects/loop", to: home.path)
        let result = home.scan()
        t.expect(result.measured < 3_000_000, "measured \(result.measured)")
    }

    t.test("a folder swapped for a link after the scan is refused") {
        let home = newSample(), result = home.scan()
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        rename(item.path!, item.path! + "-moved")
        home.link(".npm/_cacache", to: home.path + "/Documents")
        let before = manifest(home.path)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("It's a link to something else, not the thing itself."))
        t.equal(manifest(home.path), before)
    }

    t.test("an item reached through a linked parent folder is refused") {
        let home = newSample(), result = home.scan()
        let item = result.items.first { $0.path!.hasSuffix(".npm/_cacache") }!
        // Same item, same identity, but now its parent is a link to where it really lives.
        rename(home.path + "/.npm", home.path + "/Documents/npm-real")
        home.link(".npm", to: home.path + "/Documents/npm-real")
        let before = manifest(home.path)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([item], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("It's reached through a link to another folder."))
        t.equal(manifest(home.path), before)
    }
}
