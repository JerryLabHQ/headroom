import CDisk
import Darwin
import Foundation
import HeadroomCore

/// Builds a pretend home folder with a bit of everything in it. Also used by `make-sample.sh`
/// to try the app without going near real files.
struct SampleHome {
    let path: String
    let old = Date().addingTimeInterval(-200 * 86_400)
    let recent = Date().addingTimeInterval(-2 * 86_400)
    /// Multiplies file sizes, so the same layout can be tiny for tests and lifelike for the app.
    var scale = 1

    static let apps = AppIndex(apps: [
        .init(name: "Slack", bundleID: "com.tinyspeck.slackmacgap"), .init(name: "Google Chrome", bundleID: "com.google.Chrome"),
        .init(name: "Sketch", bundleID: "com.bohemiancoding.sketch3"),
    ])

    init(at path: String, scale: Int = 1) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        self.path = resolved(path)
        self.scale = scale
    }

    func file(_ relative: String, megabytes: Double = 0, text: String = "sample\n", date: Date? = nil) {
        let full = path + "/" + relative
        try! FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if megabytes > 0 {
            // Random data, so nothing can compress or share it.
            var data = Data(count: Int(megabytes * 1_000_000) * scale)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            try! data.write(to: URL(fileURLWithPath: full))
        } else { try! text.write(toFile: full, atomically: false, encoding: .utf8) }
        touch(relative, date ?? old)
    }
    func touch(_ relative: String, _ date: Date) {
        var full = path + "/" + relative
        while full.count > path.count {
            var times = [timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0), timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)]
            lutimes(full, &times)
            full = (full as NSString).deletingLastPathComponent
        }
    }
    func clone(_ from: String, _ to: String) {
        let target = path + "/" + to
        try! FileManager.default.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        precondition(clonefile(path + "/" + from, target, 0) == 0, "clone failed")
        touch(to, old)
    }
    func link(_ relative: String, to target: String) {
        let full = path + "/" + relative
        try! FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(atPath: full, withDestinationPath: target)
        touch(relative, old)
    }

    /// Creates the whole layout.
    func fill() {
        // Projects: one idle, one worked on this week, one without a lockfile, one that commits its dependencies.
        for (name, date) in [("shop-website", old), ("current-work", recent)] {
            file("Projects/\(name)/package.json", text: "{}", date: date)
            file("Projects/\(name)/package-lock.json", text: "{}", date: date)
            file("Projects/\(name)/src/index.js", text: "// my own code\n", date: date)
            file("Projects/\(name)/node_modules/react/index.js", megabytes: 3)
            file("Projects/\(name)/.next/cache/pack", megabytes: 2)
        }
        link("Projects/shop-website/node_modules/linked-package", to: path + "/Documents/thesis")
        file("Projects/no-lockfile/package.json", text: "{}")
        file("Projects/no-lockfile/node_modules/left-pad/index.js", megabytes: 1.5)
        file("Projects/not-javascript/node_modules/notes.txt", megabytes: 1.5)
        file("Projects/analysis/requirements.txt", text: "pandas\n")
        file("Projects/analysis/.venv/pyvenv.cfg", text: "home = /usr/bin\n")
        file("Projects/analysis/.venv/lib/pandas.so", megabytes: 4)
        file("Projects/analysis/env/readings.csv", megabytes: 1.2)  // called env, but not an environment

        // Two copies of a project that share their storage.
        file("Projects/twins/one/package.json", text: "{}"); file("Projects/twins/one/package-lock.json", text: "{}")
        file("Projects/twins/one/node_modules/big.bin", megabytes: 6)
        file("Projects/twins/two/package.json", text: "{}"); file("Projects/twins/two/package-lock.json", text: "{}")
        clone("Projects/twins/one/node_modules/big.bin", "Projects/twins/two/node_modules/big.bin")

        // Package managers and installed versions
        file(".npm/_cacache/content/a", megabytes: 5)
        file(".npm/_cacache/content/b", megabytes: 2)
        file("Library/Caches/Homebrew/downloads/wget.tar.gz", megabytes: 3)
        file(".m2/repository/com/me/library.jar", megabytes: 2)
        file(".nvm/versions/node/v18.0.0/bin/node", megabytes: 2); file(".nvm/versions/node/v20.0.0/bin/node", megabytes: 2)
        file(".nvm/alias/default", text: "20\n")

        // Xcode
        file("Library/Developer/Xcode/DerivedData/Weather-abcdef/Build/out.o", megabytes: 4)
        file("Library/Developer/Xcode/Archives/2024-01-05/Weather.xcarchive/app", megabytes: 2)

        // Apps
        file("Library/Caches/com.tinyspeck.slackmacgap/cache.db", megabytes: 2)
        file("Library/Caches/com.google.Chrome/Default/data", megabytes: 3)
        file("Library/Caches/mystery-tool/data", megabytes: 2)
        file("Library/Application Support/Slack/Code Cache/js", megabytes: 2)
        file("Library/Application Support/Slack/storage/messages.db", megabytes: 1.5)
        file("Library/Application Support/com.oldapp.Painter/drawings.db", megabytes: 2)
        file("Library/Caches/com.oldapp.Painter/thumbs", megabytes: 1.5)
        file("Library/Application Support/com.bohemiancoding.OldPlugin/data", megabytes: 1.5)  // same developer as Sketch
        file("Library/Logs/Slack/old.log", megabytes: 1.5)

        // Personal
        file("Documents/thesis/chapter-one.txt", text: "Years of work\n")
        file("Documents/tax-2023.pdf", megabytes: 1.5)
        file("Downloads/old-installer.dmg", megabytes: 3); file("Downloads/just-arrived.zip", megabytes: 2, date: recent)
        file("Movies/holiday.mov", megabytes: scale > 1 ? 110 / Double(scale) : 6)  // big enough to be listed by the app
        file("Library/Keychains/login.keychain-db", megabytes: 1.2)
        file("Library/Mail/V10/mailbox", megabytes: 1.2)
        file("Library/Messages/chat.db", megabytes: 1.2)
        file("Pictures/Photos Library.photoslibrary/originals/baby.heic", megabytes: 1.2)
        file(".ssh/id_ed25519", text: "private key\n")
    }

    var environment: ScanEnvironment {
        var e = ScanEnvironment(home: path, apps: Self.apps)
        e.openFiles = { OpenFiles.now() }
        return e
    }
    func scan(_ change: (inout ScanEnvironment) -> Void = { _ in }) -> ScanResult {
        var e = environment; change(&e)
        var options = ScanOptions()
        options.largeFileBytes = 5_000_000  // so the sample film can stay small
        return Scan(scope: .folder(path), options: options, environment: e).run()
    }
}
