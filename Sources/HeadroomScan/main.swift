// Read-only: scans and prints what it found. There is no way to delete anything from here.
import Foundation
import HeadroomCore

let arguments = Array(CommandLine.arguments.dropFirst())
let json = arguments.contains("--json")
let top = arguments.firstIndex(of: "--top").flatMap { arguments.indices.contains($0 + 1) ? Int(arguments[$0 + 1]) : nil } ?? 25
let folder = arguments.first { $0.hasPrefix("/") }
let scan = Scan(scope: folder.map(ScanScope.folder) ?? .wholeMac, environment: .live())
let result = scan.run()

if json {
    struct Row: Encodable { var path: String?; var name: String; var category: String; var onDisk: Int64; var frees: Int64; var suggested: Bool }
    let rows = result.items.map { Row(path: $0.path, name: $0.name, category: $0.category.rawValue, onDisk: $0.onDisk, frees: $0.frees, suggested: $0.suggested) }
    print(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self))
} else {
    func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n - 1)) + " " : s.padding(toLength: n, withPad: " ", startingAt: 0) }
    print("Read \(result.fileCount.formatted()) files, \(Format.bytes(result.measured)), in \(String(format: "%.1f", result.duration)) seconds.")
    for area in result.areas { print("  \(pad(area.area.title, 40))\(Format.bytes(area.bytes))") }
    print("  \(pad("Counted twice because files share storage", 42))\(Format.bytes(result.sharedTwice))\n")
    for category in Category.allCases {
        let items = result.items.filter { $0.category == category }
        guard !items.isEmpty else { continue }
        print("\(category.title): \(items.count) items, frees \(Format.bytes(result.ledger.frees(items)))")
        for item in items.prefix(top) {
            let mark = item.suggested ? "[x]" : item.isSelectable ? "[ ]" : " - "
            print("  \(mark) \(pad(item.name, 46))\(pad(item.owner.name, 26))\(pad(Format.bytes(item.frees), 11))\(pad("of " + Format.bytes(item.onDisk), 13))\(pad(item.consequence.title, 25))\(item.inUseBy.map { "In use: " + $0 } ?? item.note ?? "")")
        }
    }
    let suggested = result.items.filter(\.suggested)
    print("\nSelected by default: \(suggested.count) items, frees about \(Format.bytes(result.ledger.frees(suggested)))")
    print("Not scanned:"); for u in result.unseen { print("  \(u.place): \(u.detail)") }
}
