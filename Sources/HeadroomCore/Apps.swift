import AppKit
import Foundation

/// The apps on this Mac, for working out who a cache or a settings folder belongs to.
public struct AppIndex: Sendable {
    public struct App: Sendable, Hashable {
        public var name: String, bundleID: String
        public init(name: String, bundleID: String) { self.name = name; self.bundleID = bundleID }
    }

    private var byID: [String: App] = [:]
    private var byName: [String: App] = [:]
    private var vendors: Set<String> = []
    private var asksLaunchServices = false

    public init(apps: [App], asksLaunchServices: Bool = false) {
        for app in apps { add(app) }
        self.asksLaunchServices = asksLaunchServices
    }

    private mutating func add(_ app: App) {
        byID[app.bundleID.lowercased()] = app
        byName[app.name.lowercased()] = app
        if let vendor = Self.vendor(app.bundleID) { vendors.insert(vendor) }
    }

    /// Reads the Applications folders. Looks two levels down, which covers suites such as Adobe's.
    public static func installed(home: String) -> AppIndex {
        var apps: [App] = []
        let fm = FileManager.default
        func visit(_ folder: String, depth: Int) {
            for name in (try? fm.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = folder + "/" + name
                if name.hasSuffix(".app") {
                    let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist")
                    if let id = info?["CFBundleIdentifier"] as? String {
                        apps.append(App(name: String(name.dropLast(4)), bundleID: id))
                    }
                } else if depth < 2, !name.hasPrefix(".") {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { visit(path, depth: depth + 1) }
                }
            }
        }
        for folder in ["/Applications", "/System/Applications", "/System/Library/CoreServices", home + "/Applications"] {
            visit(folder, depth: folder.hasPrefix("/System/Library") ? 2 : 0)
        }
        return AppIndex(apps: apps, asksLaunchServices: true)
    }

    static func vendor(_ id: String) -> String? {
        let parts = id.lowercased().split(separator: ".")
        return parts.count >= 3 ? parts.prefix(2).joined(separator: ".") : nil
    }

    /// Strips the endings macOS and app frameworks add to a bundle identifier.
    static func normalise(_ name: String) -> String {
        var n = name
        for suffix in [".plist", ".savedState", ".binarycookies", ".ShipIt", ".LSSharedFileList"] where n.hasSuffix(suffix) {
            n = String(n.dropLast(suffix.count))
        }
        return n
    }

    /// `com.example.App`, as opposed to a plain name such as `Steam`.
    static func looksLikeBundleID(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, topLevelDomains.contains(parts[0].lowercased()) else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
    }
    private static let topLevelDomains: Set<String> = [
        "com", "org", "net", "io", "app", "dev", "me", "co", "us", "uk", "de", "fr", "ru", "jp", "cn", "ch", "nl", "se", "eu",
        "tv", "ai", "in", "it", "es", "at", "be", "ca", "au", "br", "kr", "tw", "hk", "sg", "pl", "cz", "no", "fi", "dk", "edu",
        "info", "biz", "xyz", "cc", "im", "sh", "gg", "so", "to", "ly", "fm", "is", "id", "design", "software",
    ]

    /// The installed app a file or folder name belongs to.
    public func app(for rawName: String) -> App? {
        let name = Self.normalise(rawName).lowercased()
        if let app = byID[name] ?? byName[name] { return app }
        if Self.looksLikeBundleID(name) {
            // com.example.App.helper belongs to com.example.App.
            var parts = name.split(separator: ".")
            while parts.count > 3 {
                parts.removeLast()
                if let app = byID[parts.joined(separator: ".")] { return app }
            }
            // com.example.App belongs with com.example.App.Pro if that's what is installed.
            if let match = byID.first(where: { $0.key.hasPrefix(name + ".") }) { return match.value }
        }
        return nil
    }

    /// Whether anything from the same developer is installed, or macOS knows of an app with this identifier
    /// somewhere else. Either way it's too risky to call the files left over.
    func mayStillBeNeeded(_ rawName: String) -> Bool {
        let name = Self.normalise(rawName)
        if let vendor = Self.vendor(name), vendors.contains(vendor) { return true }
        guard asksLaunchServices else { return false }
        return !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: name).isEmpty
    }

    func hasVendor(named name: String) -> Bool { vendors.contains { $0.split(separator: ".").last.map(String.init) == name } }

    /// Bundle identifiers of the apps that are open now.
    public static func running() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
    }
}
