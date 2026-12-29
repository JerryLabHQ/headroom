import CDisk
import Foundation
import Security

struct DirectoryEntry {
    var name: String
    var type: UInt32
    var flags: UInt32
    var links: UInt32
    var isMountPoint: Bool
    var failed: Bool
    var device: Int32
    var inode: UInt64
    var created: Int64
    var modified: Int64
    var allocated: Int64
    var privateBytes: Int64
    var mayShare: Bool
    var cloneID: UInt64
    var cloneRefs: UInt32

    var isDirectory: Bool { type == 2 }
    var isFile: Bool { type == 1 }
    /// A cloud file or folder whose contents aren't on this Mac.
    var isPlaceholder: Bool { flags & 0x4000_0000 != 0 }
}

/// One folder's contents, read in bulk.
final class DirectoryListing {
    var entries: [DirectoryEntry] = []

    func read(_ path: String, buffer: UnsafeMutableRawPointer, size: Int) -> Int32 {
        entries.removeAll(keepingCapacity: true)
        return cd_list_directory(path, buffer, size, { entry, context in
            let list = Unmanaged<DirectoryListing>.fromOpaque(context!).takeUnretainedValue()
            let e = entry!.pointee
            list.entries.append(DirectoryEntry(
                name: String(cString: e.name), type: e.type, flags: e.flags, links: e.link_count,
                isMountPoint: e.mount_point != 0, failed: e.error != 0, device: e.device, inode: e.file_id,
                created: e.created, modified: e.modified, allocated: Int64(e.allocated),
                privateBytes: Int64(e.private_bytes), mayShare: e.may_share != 0,
                cloneID: e.clone_id, cloneRefs: e.clone_refs))
        }, Unmanaged.passUnretained(self).toOpaque())
    }
}

public enum FreeSpace {
    /// Bytes actually free now. Excludes space macOS calls "purgeable".
    public static func now(_ path: String) -> Int64 { cd_free_bytes(path) }

    /// Bytes used by the volume holding `path`, without the other volumes in the same container.
    static func usedByVolume(_ path: String) -> Int64? { let n = cd_volume_used(path); return n < 0 ? nil : n }

    /// APFS gives space back a moment after a deletion, so wait for the number to stop moving.
    public static func settled(_ path: String, timeout: TimeInterval = 6) -> Int64 {
        let deadline = Date().addingTimeInterval(timeout)
        var last = now(path), stable = 0
        while Date() < deadline, stable < 4 {
            Thread.sleep(forTimeInterval: 0.25)
            let current = now(path)
            stable = current == last ? stable + 1 : 0
            last = current
        }
        return last
    }

    /// Time Machine snapshots kept on this Mac. While one exists, it can hold on to deleted files.
    public static func localSnapshots(_ path: String) -> Int {
        guard let out = Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", path], timeout: 10), out.status == 0 else { return 0 }
        return out.output.split(separator: "\n").filter { $0.hasPrefix("com.apple.") }.count
    }
}

/// Which files running programs have open.
public struct OpenFiles: Sendable {
    struct Use: Sendable { var path: String; var process: String; var isShell: Bool }
    private let uses: [Use]       // sorted by path

    init(uses: [Use]) { self.uses = uses.sorted { $0.path < $1.path } }
    public static let none = OpenFiles(uses: [])

    public static func now() -> OpenFiles {
        final class Box { var uses: [Use] = []; var names: [Int32: String] = [:] }
        let box = Box()
        let me = getpid()
        cd_open_paths({ pid, path, context in
            let box = Unmanaged<Box>.fromOpaque(context!).takeUnretainedValue()
            let path = String(cString: path!)
            // The executable is always reported first for each process.
            let name = box.names[pid] ?? {
                let n = OpenFiles.displayName(path); box.names[pid] = n; return n
            }()
            box.uses.append(Use(path: path, process: name, isShell: OpenFiles.shells.contains(name)))
        }, Unmanaged.passUnretained(box).toOpaque())
        let own = box.names[me]
        return OpenFiles(uses: box.uses.filter { $0.process != own || own == nil })
    }

    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "login", "tcsh", "tmux", "screen"]

    static func displayName(_ executable: String) -> String {
        if let app = executable.range(of: ".app/") {
            return ((String(executable[..<app.lowerBound]) as NSString).lastPathComponent)
        }
        return (executable as NSString).lastPathComponent
    }

    /// The name of a program using `path` or anything in it. A shell that is merely sitting in a
    /// folder doesn't count.
    public func user(of path: String) -> String? {
        var low = 0, high = uses.count
        while low < high {
            let mid = (low + high) / 2
            if uses[mid].path < path { low = mid + 1 } else { high = mid }
        }
        let prefix = path + "/"
        while low < uses.count, uses[low].path.hasPrefix(path) {
            if !uses[low].isShell, uses[low].path == path || uses[low].path.hasPrefix(prefix) { return uses[low].process }
            low += 1
        }
        return nil
    }
}

/// A command line tool that isn't part of macOS.
///
/// Tools such as docker often live in folders any program can write to, so the tool's signature is checked right
/// before each run against who should have made it. `Shell` also starts it without this app's Full Disk Access.
public struct ExternalTool: Sendable {
    let path: String
    /// A code signing requirement, or nil to run without checking (tests only).
    let requirement: String?
    var environment: [String: String] = [:]

    static func team(_ id: String) -> String { "anchor apple generic and certificate leaf[subject.OU] = \"\(id)\"" }

    var isTrusted: Bool {
        guard let requirement else { return true }
        var code: SecStaticCode?, rule: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule else { return false }
        return SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess
    }

    func run(_ arguments: [String], timeout: TimeInterval) -> Shell.Output? {
        isTrusted ? Shell.run(path, arguments, timeout: timeout, environment: environment) : nil
    }
}

/// Runs a command line tool and collects what it prints.
public enum Shell {
    public struct Output: Sendable { public var status: Int32; public var output: String; public var error: String }

    public static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval, environment extra: [String: String] = [:]) -> Output? {
        // Nothing from this app's own environment that could change what a tool loads or talks to.
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "USER": NSUserName(),
                           "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"].merging(extra) { $1 }
        var argv = ([tool] + arguments).map { strdup($0) } + [nil], envp = environment.map { strdup($0 + "=" + $1) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        let out = Pipe(), err = Pipe()
        var pid: Int32 = 0
        guard cd_spawn(tool, &argv, &envp, out.fileHandleForWriting.fileDescriptor, err.fileHandleForWriting.fileDescriptor, &pid) == 0 else { return nil }
        try? out.fileHandleForWriting.close(); try? err.fileHandleForWriting.close()

        final class Sink: @unchecked Sendable { var data = Data() }
        let outSink = Sink(), errSink = Sink(), readers = DispatchGroup()
        for (pipe, sink) in [(out, outSink), (err, errSink)] {
            readers.enter()
            DispatchQueue.global().async { sink.data = pipe.fileHandleForReading.readDataToEndOfFile(); readers.leave() }
        }
        final class Exit: @unchecked Sendable { var status: Int32 = 0 }
        let exit = Exit(), finished = DispatchSemaphore(value: 0), child = pid
        DispatchQueue.global().async {
            while waitpid(child, &exit.status, 0) == -1, errno == EINTR {}
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut { kill(child, SIGTERM); return nil }
        _ = readers.wait(timeout: .now() + 2)
        // The exit code, or 128 plus the signal that stopped it.
        let signal = exit.status & 0x7f
        return Output(status: signal == 0 ? (exit.status >> 8) & 0xff : 128 + signal,
                      output: String(decoding: outSink.data, as: UTF8.self), error: String(decoding: errSink.data, as: UTF8.self))
    }
}
