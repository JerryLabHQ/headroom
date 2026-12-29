import Foundation
import HeadroomCore

func protectionTests() {
    t.section("Protected locations are refused even if selected")

    t.test("keychains, Mail, Messages, Photos and keys in a home folder survive being selected") {
        let home = newSample(), result = home.scan()
        let targets = ["Library/Keychains", "Library/Keychains/login.keychain-db", "Library/Mail", "Library/Mail/V10", "Library/Mail/V10/mailbox",
                       "Library/Messages/chat.db", "Pictures/Photos Library.photoslibrary", "Pictures/Photos Library.photoslibrary/originals",
                       "Pictures/Photos Library.photoslibrary/originals/baby.heic", ".ssh", ".ssh/id_ed25519"]
        let before = manifest(home.path)
        for target in targets { t.expect(before["/" + target] != nil, "\(target) is missing from the sample") }
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean(targets.map { forced(home.path + "/" + $0) }, ledger: result.ledger)
        t.expect(report.outcomes.allSatisfy { if case .skipped = $0.status { true } else { false } }, "\(report.outcomes.map(\.status))")
        t.equal(manifest(home.path), before, "the home folder")
    }

    t.test("each one is refused on its own too") {
        let home = newSample(), policy = home.scan().policy
        for target in ["Library/Keychains", "Library/Mail", "Library/Messages", "Library/Photos", "Library/Safari", "Library/Calendars", "Library/Mobile Documents/com~apple~CloudDocs/x",
                       "Library/Group Containers/abc", ".ssh/id_ed25519", ".aws/credentials", ".gnupg", ".Trash/x", ".zshrc"] {
            t.expect(policy.protection(of: home.path + "/" + target) != nil, "\(target) was allowed")
        }
    }

    t.test("macOS, apps and system keychains are refused (real paths, nothing can be moved)") {
        let home = newSample(filled: false), result = home.scan(), tripwire = TripwireTrash()
        let targets = ["/", "/System", "/System/Library/CoreServices/Finder.app", "/usr/bin/ssh", "/bin/ls", "/sbin", "/private/etc/hosts", "/private/var/db",
                       "/Library/Keychains/System.keychain", "/Library/Preferences", "/Applications", "/Applications/Safari.app", "/opt/homebrew", "/Users", "/Volumes", "/private/tmp"]
        let report = cleaner(result, home.environment, trash: tripwire).clean(targets.map { forced($0) }, ledger: result.ledger)
        t.equal(tripwire.requests, [], "asked to move")
        t.equal(report.problems.count, report.outcomes.count, "refused")
        for target in targets { t.expect(result.policy.protection(of: target) != nil, "\(target) was allowed") }
    }

    t.test("this Mac's real personal folders are refused, whichever folder was scanned") {
        let home = newSample(filled: false), result = home.scan(), real = NSHomeDirectory(), tripwire = TripwireTrash()
        let targets = ["", "/Library", "/Library/Keychains", "/Library/Mail", "/Library/Messages", "/Library/Photos", "/Pictures/Photos Library.photoslibrary", "/Documents", "/Desktop", "/Downloads", "/.ssh"].map { real + $0 }
        _ = cleaner(result, home.environment, trash: tripwire).clean(targets.map { forced($0) }, ledger: result.ledger)
        t.equal(tripwire.requests, [], "asked to move")
        for target in targets { t.expect(result.policy.protection(of: target) != nil, "\(target) was allowed") }
    }

    t.test("different capitals or odd paths don't get around it") {
        let home = newSample(), result = home.scan(), h = home.path
        let targets = [h + "/library/KEYCHAINS", h + "/LIBRARY/mail/v10", h + "/pictures/photos library.PHOTOSLIBRARY", h + "/Documents/../Library/Keychains",
                       h + "/Library/Caches/../Keychains", h + "/./.ssh", h + "//.ssh", h + "/.ssh/", "relative/path", ""]
        let before = manifest(h)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean(targets.map { forced($0, identity: FileIdentity.current($0)?.identity) }, ledger: result.ledger)
        t.equal(report.inTrash.count, 0, "moved")
        t.equal(manifest(h), before)
    }

    t.test("standard folders themselves are refused, though things inside them aren't") {
        let home = newSample(), policy = home.scan().policy
        for folder in ["", "/Library", "/Library/Caches", "/Library/Application Support", "/Library/Logs", "/Documents", "/Desktop", "/Downloads", "/.config", "/.cache"] {
            t.expect(policy.protection(of: home.path + folder) != nil, "\(folder) was allowed")
        }
        t.equal(policy.protection(of: home.path + "/Library/Caches/com.example.app"), nil)
        t.equal(policy.protection(of: home.path + "/Downloads/old.dmg"), nil)
    }

    t.test("a folder with a photo library or keychain hidden deep inside is refused") {
        let home = newSample(filled: false)
        home.file("Old Mac/backup/Pictures/Family.photoslibrary/originals/1.heic", megabytes: 1)
        home.file("Other/keys/login.keychain-db", text: "secret")
        let result = home.scan(), before = manifest(home.path)
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([forced(home.path + "/Old Mac"), forced(home.path + "/Other")], ledger: result.ledger)
        t.equal(report.problems.count, 2, "refused")
        t.equal(manifest(home.path), before)
    }

    t.test("a project's Git history is refused") {
        let home = newSample(filled: false)
        home.file("Projects/app/.git/objects/pack/a.pack", megabytes: 2)
        let policy = home.scan().policy
        t.expect(policy.protection(of: home.path + "/Projects/app/.git") != nil, ".git was allowed")
        t.expect(policy.protection(of: home.path + "/Projects/app/.git/objects") != nil, ".git/objects was allowed")
    }

    t.test("anything outside the scanned folder is refused") {
        let home = newSample(filled: false), result = home.scan(), elsewhere = newFolder("elsewhere")
        let other = try SampleHome(at: elsewhere); other.file("keep/me.txt")
        let report = cleaner(result, home.environment, trash: FolderTrash(folder: newFolder("trash"))).clean([forced(elsewhere + "/keep")], ledger: result.ledger)
        t.equal(report.outcomes.first?.status, .skipped("It's outside the folders that were scanned."))
        t.expect(FileManager.default.fileExists(atPath: elsewhere + "/keep/me.txt"), "it was moved")
    }
}
