import Foundation
import HeadroomCore

/// Uses the real Trash code, on a small disk image, so the Trash in your home folder isn't involved.
func volumeTests() {
    t.section("The real Trash and real free space (on a temporary disk image)")

    t.test("moves to the Trash, frees nothing until emptied, then frees what was promised") {
        let image = newFolder("image") + "/test.sparseimage", mount = newFolder("mount")
        shell("/usr/bin/hdiutil", "create", "-quiet", "-size", "300m", "-fs", "APFS", "-volname", "HeadroomTest", "-type", "SPARSE", image)
        shell("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", mount, image)
        defer { shell("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount) }
        let home = try SampleHome(at: mount + "/home")
        for name in ["one", "two"] {
            home.file("Projects/\(name)/package.json", text: "{}"); home.file("Projects/\(name)/package-lock.json", text: "{}")
        }
        home.file("Projects/one/node_modules/shared.bin", megabytes: 20)
        home.clone("Projects/one/node_modules/shared.bin", "Projects/two/node_modules/shared.bin")
        home.file(".npm/_cacache/data", megabytes: 15)
        home.file("Documents/keep.txt")
        sync()

        let result = home.scan(), c = Cleaner(policy: result.policy, environment: home.environment, volumePath: mount, runningApps: { [] })
        let chosen = result.items.filter(\.suggested)
        t.equal(chosen.count, 3, "selected")
        let sum = chosen.reduce(0) { $0 + $1.onDisk }
        let report = c.clean(chosen, ledger: result.ledger)
        t.equal(report.inTrash.count, 3, "moved: \(report.outcomes.map(\.status))")
        for case .trashed(let path) in report.outcomes.map(\.status) { t.expect(path.contains("/.Trashes/"), "went to \(path)") }
        t.expect(abs(report.freed) < 1_000_000, "free space changed by \(report.freed) before emptying")
        t.expect((34_900_000...35_500_000).contains(report.expected), "promised \(report.expected)")
        t.expect(sum > 54_000_000, "adding up sizes would have promised \(sum)")

        let emptied = c.emptyFromTrash(report)
        t.equal(emptied.deleted.count, 3, "deleted")
        t.expect(abs(emptied.freed - report.expected) < 2_000_000, "promised \(report.expected), freed \(emptied.freed)")
        t.expect(FileManager.default.fileExists(atPath: home.path + "/Documents/keep.txt"), "a document went missing")
        print("          promised \(Format.bytes(report.expected)), freed \(Format.bytes(emptied.freed)); adding up folder sizes would have said \(Format.bytes(sum))")
    }

    t.test("read-only folders, like Go's, can still be deleted from the Trash") {
        let home = newSample(filled: false)
        home.file("go/pkg/mod/lib/a.go", megabytes: 1.5)
        chmod(home.path + "/go/pkg/mod/lib", 0o555)
        let result = home.scan(), c = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash")))
        let done = c.emptyFromTrash(c.clean(result.items.filter { $0.path!.hasSuffix("pkg/mod") }, ledger: result.ledger))
        t.equal(done.outcomes.map(\.status), [.deleted])
    }
}
