import HeadroomCore
import SwiftUI

/// Where the space went, folder by folder.
@MainActor struct FoldersView: View {
    private let model = AppModel.shared
    @State private var trail: [Node] = []
    @State private var chosen: String?

    private struct Row: Identifiable { var node: Node?; var name: String; var bytes: Int64; var files: Int; var id: String { name } }

    private var roots: [Node] { model.result?.roots.sorted { $0.total > $1.total } ?? [] }

    private func rootName(_ node: Node) -> String {
        if node.name == NSHomeDirectory() { return "Home folder" }
        if node.name.hasPrefix("/private/var/folders/") { return "Temporary files for your account" }
        return Format.path(node.name)
    }

    private var rows: [Row] {
        guard let current = trail.last else {
            return roots.map { Row(node: $0, name: rootName($0), bytes: $0.total, files: $0.files) }
        }
        var rows = current.children.filter { $0.total > 0 }.map { Row(node: $0, name: $0.name, bytes: $0.total, files: $0.files) }
        let loose = current.total - current.children.reduce(0) { $0 + $1.total }
        if loose > 0 { rows.append(Row(node: nil, name: "Files in this folder", bytes: loose, files: current.files - current.children.reduce(0) { $0 + $1.files })) }
        return rows.sorted { $0.bytes > $1.bytes }
    }

    var body: some View {
        let rows = rows, largest = max(rows.first?.bytes ?? 1, 1)
        VStack(spacing: 0) {
            breadcrumbs.padding(.horizontal, 20).padding(.vertical, 10)
            Divider()
            List(rows, selection: $chosen) { row in
                HStack(spacing: 12) {
                    Image(systemName: row.node == nil ? "doc.on.doc" : "folder.fill").foregroundStyle(row.node == nil ? Color.secondary : Color.accentColor).frame(width: 20)
                    Text(row.name).lineLimit(1).truncationMode(.middle).frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                    Capsule().fill(.quaternary).frame(width: 180, height: 6)
                        .overlay(alignment: .leading) { Capsule().fill(Color.accentColor).frame(width: max(2, 180 * CGFloat(row.bytes) / CGFloat(largest))) }
                        .accessibilityHidden(true)
                    Text(Format.bytes(row.bytes)).monospacedDigit().frame(width: 84, alignment: .trailing)
                    Text(Format.count(row.files, "file")).foregroundStyle(.secondary).monospacedDigit().frame(width: 110, alignment: .trailing)
                    Button("Open", systemImage: "chevron.right") { open(row) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).opacity(row.node?.children.isEmpty == false ? 1 : 0)
                        .disabled(row.node?.children.isEmpty != false).probe("open-\(row.name)")
                }
                .padding(.vertical, 3)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let node = rows.first(where: { $0.id == ids.first })?.node { Button("Show in Finder") { model.showInFinder(node.path) } }
            } primaryAction: { ids in
                if let row = rows.first(where: { $0.id == ids.first }) { open(row) }
            }
        }
        .navigationTitle("Folders")
        .navigationSubtitle("Sizes match du. Storage shared between copies is counted in each place.")
        .onAppear(perform: start)
        .onChange(of: model.result?.finished) { trail = []; start() }
    }

    /// Skips a list of one: scanning a single folder opens straight into it.
    private func start() { if trail.isEmpty, roots.count == 1 { trail = roots } }

    private func open(_ row: Row) {
        guard let node = row.node, !node.children.isEmpty else { return }
        trail.append(node); chosen = nil
    }

    private var breadcrumbs: some View {
        HStack(spacing: 4) {
            if roots.count > 1 { crumb("This Mac", depth: 0) }
            ForEach(Array(trail.enumerated()), id: \.offset) { index, node in
                if index > 0 || roots.count > 1 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                crumb(index == 0 ? rootName(node) : node.name, depth: index + 1)
            }
            Spacer()
            if let node = trail.last { Text(Format.bytes(node.total)).fontWeight(.medium).monospacedDigit() }
        }
    }
    private func crumb(_ title: String, depth: Int) -> some View {
        Button(title) { trail = Array(trail.prefix(depth)) }
            .buttonStyle(.plain).foregroundStyle(depth == trail.count ? .primary : .secondary).fontWeight(depth == trail.count ? .medium : .regular)
            .lineLimit(1).disabled(depth == trail.count)
    }
}

@MainActor struct UnseenView: View {
    private let model = AppModel.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !model.hasFullDiskAccess {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Let Headroom see more").font(.headline)
                        Text("Full Disk Access is a macOS permission that lets an app read folders macOS normally keeps private. Headroom uses it only to scan. Nothing it reads leaves this Mac.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        VStack(alignment: .leading, spacing: 6) {
                            step(1, "Open Privacy & Security in System Settings, then Full Disk Access.")
                            step(2, "Turn on Headroom. If it isn't listed, click the plus button and choose it.")
                            step(3, "Quit and reopen Headroom, then scan again.")
                        }
                        Button("Open Full Disk Access Settings") { model.openPrivacySettings() }.controlSize(.large).padding(.top, 2)
                    }
                    .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                }
                section("Would be scanned with Full Disk Access", [.needsFullDiskAccess, .waitingForPermission, .denied])
                section("Never offered for deletion", [.personal, .cloud])
                section("Needs another app", [.toolUnavailable])
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .navigationTitle("Not scanned").navigationSubtitle("What the scan couldn't see, and why")
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) { Text("\(n).").monospacedDigit().foregroundStyle(.secondary); Text(text) }
    }
    @ViewBuilder private func section(_ title: String, _ reasons: Set<Unseen.Reason>) -> some View {
        let places = (model.result?.unseen ?? []).filter { reasons.contains($0.reason) }
        if !places.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                ForEach(places) { place in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(place.place)
                        Text(place.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
