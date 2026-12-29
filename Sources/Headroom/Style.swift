import HeadroomCore
import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension DiskArea {
    /// Hues chosen to stay distinct for people with colour blindness, in light and dark.
    var color: Color {
        switch self {
        case .yourFiles: Color(light: 0x257DE0, dark: 0x338CED)
        case .appData: Color(light: 0xF47230, dark: 0xE76624)
        case .caches: Color(light: 0x00B894, dark: 0x00A888)
        case .hidden: Color(light: 0xF2A600, dark: 0xD28E05)
        case .apps: Color(light: 0xEE7FAC, dark: 0xE24D8B)
        case .macOS: Color(light: 0x8A8A8E, dark: 0x8E8E93)
        case .notScanned: Color(light: 0xBCBCC0, dark: 0x5A5A5E)
        }
    }
}

extension HeadroomCore.Category {
    var symbol: String {
        switch self {
        case .projects: "hammer"
        case .packages: "shippingbox"
        case .toolchains: "wrench.and.screwdriver"
        case .xcode: "iphone"
        case .docker: "square.stack.3d.up"
        case .appCaches: "bolt.horizontal"
        case .logs: "doc.plaintext"
        case .temporary: "clock"
        case .leftovers: "app.dashed"
        case .downloads: "arrow.down.circle"
        case .largeFiles: "doc"
        case .unidentified: "questionmark.folder"
        }
    }
    static let groups: [(title: String, categories: [HeadroomCore.Category])] = [
        ("Developer", [.projects, .packages, .toolchains, .xcode, .docker]),
        ("Apps and System", [.appCaches, .logs, .temporary, .leftovers]),
        ("Your Decision", [.downloads, .largeFiles, .unidentified]),
    ]
}

extension Consequence {
    var symbol: String {
        switch self {
        case .rebuilt: "arrow.triangle.2.circlepath"
        case .download: "arrow.down.to.line"
        case .gone: "exclamationmark.triangle.fill"
        case .unknown: "questionmark.circle"
        }
    }
    var tint: Color {
        switch self {
        case .rebuilt, .download: .secondary
        case .gone: Color(light: 0xB25000, dark: 0xFF9F0A)
        case .unknown: .secondary
        }
    }
}

@MainActor struct ConsequenceLabel: View {
    let consequence: Consequence
    var body: some View {
        Label {
            Text(consequence == .download ? "Download again" : consequence.title).foregroundStyle(consequence == .gone ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        } icon: {
            Image(systemName: consequence.symbol).foregroundStyle(consequence.tint)
        }
        .labelStyle(TightLabel())
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.frame(width: 16); configuration.title }.lineLimit(1)
    }
}

/// "about 412 MB": figures are what the scan expects, not a promise.
func about(_ bytes: Int64) -> String { "about " + Format.bytes(bytes) }

@MainActor struct Note<Actions: View>: View {
    var symbol: String
    var title: String
    var text: String
    @ViewBuilder var actions: Actions
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }
}
extension Note where Actions == EmptyView {
    init(symbol: String, title: String, text: String) { self.init(symbol: symbol, title: title, text: text) { EmptyView() } }
}
