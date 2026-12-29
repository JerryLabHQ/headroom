import Foundation
import HeadroomCore

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.first == "--make-sample", arguments.count >= 2 {
    let sample = try SampleHome(at: arguments[1], scale: arguments.count > 2 ? Int(arguments[2]) ?? 1 : 1)
    sample.fill()
    print(sample.path)
    exit(0)
}

// Each group has its own folder, so test.sh runs them side by side.
let groups: [(name: String, run: () -> Void)] = [
    ("deletion", deletionTests), ("protection", protectionTests), ("scan", scanTests), ("tools", toolTests), ("volume", volumeTests), ("review", reviewTests), ("history", historyTests),
]
if arguments.first == "--groups" { print(groups.map(\.name).joined(separator: "\n")); exit(0) }
let group = arguments.first == "--group" && arguments.count > 1 ? arguments[1] : nil

let t = Harness(filter: group == nil ? arguments.first : nil)
let workspace = NSTemporaryDirectory() + "headroom-tests-\(getpid())"
guard FreeSpace.now(NSTemporaryDirectory()) > 1_000_000_000 else {
    print("Not running: the tests need about 200 MB for sample files, and this disk has less than 1 GB free.")
    exit(1)
}
try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
t.cleanUp = {
    for name in (try? FileManager.default.contentsOfDirectory(atPath: workspace)) ?? [] {
        try? FileManager.default.removeItem(atPath: workspace + "/" + name)
    }
}
var made = 0
func newFolder(_ name: String) -> String {
    made += 1
    let path = workspace + "/\(made)-\(name)"
    try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return resolved(path)
}
func newSample(filled: Bool = true) -> SampleHome {
    let s = try! SampleHome(at: newFolder("home")); if filled { s.fill() }; return s
}
func cleaner(_ result: ScanResult, _ environment: ScanEnvironment, trash: any Trash, history: CleanHistory? = nil, running: Set<String> = []) -> Cleaner {
    Cleaner(policy: result.policy, environment: environment, trash: trash, volumePath: workspace, history: history, runningApps: { running })
}
/// An item as it would be if something had gone wrong and a dangerous path had been selected.
func forced(_ path: String, identity: FileIdentity? = nil) -> CleanItem {
    CleanItem(id: path, category: .unidentified, name: path, path: path, what: "", owner: .unknown, lastUsed: LastUsed(nil, .notRecorded),
              consequence: .rebuilt, consequenceDetail: "", onDisk: 1, frees: 1,
              removal: .trash(identity ?? FileIdentity.current(path)?.identity ?? FileIdentity(device: 0, inode: 0), isDirectory: true), suggested: true)
}

for each in groups where group == nil || each.name == group { each.run() }

try? FileManager.default.removeItem(atPath: workspace)
exit(t.summary())
