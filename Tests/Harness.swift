import CDisk
import Foundation
import HeadroomCore

/// A very small test runner: XCTest isn't part of the Command Line Tools.
final class Harness {
    private var failures: [String] = []
    private var passed = 0, failed = 0, checks = 0
    private let filter: String?
    /// Runs after every test, so samples never pile up on the disk.
    var cleanUp: () -> Void = {}
    init(filter: String?) { self.filter = filter }

    func section(_ name: String) { if filter == nil { print("\n\(name)") } }

    func test(_ name: String, _ body: () throws -> Void) {
        if let filter, !name.localizedCaseInsensitiveContains(filter) { return }
        failures = []
        defer { cleanUp() }
        do { try body() } catch { failures.append("threw \(error)") }
        if failures.isEmpty { passed += 1; print("  ok    \(name)") }
        else { failed += 1; print("  FAIL  \(name)"); failures.forEach { print("          \($0)") } }
    }
    func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        if !condition { failures.append("line \(line): \(message())") }
    }
    func equal<T: Equatable>(_ a: T, _ b: T, _ what: String = "", line: Int = #line) {
        expect(a == b, "\(what) expected \(b), got \(a)", line: line)
    }
    func summary() -> Int32 {
        print("\n\(passed) passed, \(failed) failed, \(checks) checks")
        return failed == 0 ? 0 : 1
    }
}

/// Moves things into a folder of the test's own, so the real Trash is never involved.
struct FolderTrash: Trash {
    var folder: String
    func accept(_ path: String) throws -> String {
        let target = folder + "/" + UUID().uuidString + "-" + (path as NSString).lastPathComponent
        guard rename(path, target) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return target
    }
    func holds(_ path: String) -> Bool { (path as NSString).deletingLastPathComponent == folder }
}

/// Used wherever a real path is involved: records the request and moves nothing, ever.
final class TripwireTrash: Trash, @unchecked Sendable {
    private(set) var requests: [String] = []
    func accept(_ path: String) throws -> String { requests.append(path); throw CocoaError(.fileWriteNoPermission) }
    func holds(_ path: String) -> Bool { false }
}

/// Every path under a folder with its type, size, contents' checksum and link target.
func manifest(_ root: String) -> [String: String] {
    var result: [String: String] = [:]
    func visit(_ path: String) {
        var s = stat()
        guard lstat(path, &s) == 0 else { return }
        let relative = String(path.dropFirst(root.count))
        switch s.st_mode & S_IFMT {
        case S_IFDIR:
            result[relative] = "folder"
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { visit(path + "/" + name) }
        case S_IFLNK:
            result[relative] = "link to " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "?")
        default:
            let data = (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)) ?? Data()
            var hash: UInt64 = 0xcbf29ce484222325
            data.withUnsafeBytes { for b in stride(from: 0, to: $0.count, by: max(1, $0.count / 4096)) { hash = (hash ^ UInt64($0[b])) &* 0x100000001b3 } }
            result[relative] = "file \(s.st_size) \(hash) \(s.st_mtimespec.tv_sec)"
        }
    }
    visit(root)
    return result
}

/// The path with every link resolved, as the app sees it.
func resolved(_ path: String) -> String {
    guard let r = realpath(path, nil) else { return path }
    defer { free(r) }
    return String(cString: r)
}

@discardableResult
func shell(_ tool: String, _ arguments: String...) -> String {
    let r = Shell.run(tool, arguments, timeout: 120)
    if r?.status != 0 { print("          \(tool) \(arguments.joined(separator: " ")): \(r?.error ?? "didn't run")") }
    return r?.output ?? ""
}

func du(_ path: String) -> Int64 { Int64(shell("/usr/bin/du", "-sk", path).split(separator: "\t").first ?? "") ?? -1 }
