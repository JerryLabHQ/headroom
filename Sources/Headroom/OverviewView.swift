import HeadroomCore
import SwiftUI

@MainActor struct OverviewView: View {
    private let model = AppModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if model.phase == .scanning { ScanningHeader() } else if let result = model.result { DiskSummary(result: result) }
                if let report = model.report, !report.inTrash.isEmpty { TrashReminder(report: report) }
                EarlierInTrash()
                if let folder = model.newlyAllowed {
                    Note(symbol: "lock.open", title: "Headroom can now look in \(folder)", text: "You allowed it after the last scan had finished.") {
                        Button("Scan Again") { model.startScan() }
                    }
                }
                if model.phase == .ready, let result = model.result { unscanned(result) }
                CategoryTable()
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(model.phase == .scanning ? "Scanning" : "Overview")
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        guard model.phase == .ready, let r = model.result else { return "" }
        return "\(model.scopeTitle), \(r.fileCount.formatted()) files in \(Format.count(Int(r.duration.rounded(.up)), "second"))" + (r.wasStopped ? ", stopped early" : "")
    }

    /// Names the folders that were really missed, since macOS can allow some and not others.
    private func keptOut(_ result: ScanResult) -> String {
        let missed = ["Desktop", "Documents", "Downloads"].filter { name in result.unseen.contains { $0.place == name } }
        let examples = (missed + ["the Trash", "other apps' private data"]).formatted(.list(type: .and))
        return "macOS keeps apps out of some places until you allow it, such as \(examples)."
    }

    @ViewBuilder private func unscanned(_ result: ScanResult) -> some View {
        if let hidden = result.areas.first(where: { $0.area == .notScanned })?.bytes, hidden > result.volume.used / 20, !model.hasFullDiskAccess {
            Note(symbol: "eye.slash", title: "\(Format.bytes(hidden)) hasn't been scanned",
                 text: "\(keptOut(result))") {
                Button("See What's Missing") { model.page = .unseen }.probe("see-missing")
            }
        }
    }
}

@MainActor private struct ScanningHeader: View {
    private let model = AppModel.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(Format.bytes(model.progress.bytes)) read so far").font(.title2).fontWeight(.semibold).monospacedDigit().contentTransition(.numericText())
            ProgressView().progressViewStyle(.linear)
            HStack {
                Text(model.progress.isFinishing ? "Working out what each item is…" : Format.path(model.progress.current)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("\(model.progress.files.formatted()) files").monospacedDigit()
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }
}

@MainActor struct DiskSummary: View {
    private let model = AppModel.shared
    let result: ScanResult
    init(result: ScanResult) { self.result = result }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(Format.bytes(model.freeNow ?? result.volume.free)) free of \(Format.bytes(result.volume.total)) on \(result.volume.name)")
                .font(.title2).fontWeight(.semibold)
            if !result.areas.isEmpty {
                DiskBar(areas: result.areas, volume: result.volume)
                if let free = model.freeNow, free > result.volume.free {
                    Text("The breakdown is from before your last clean. Scan again to update it.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// One bar for the whole disk. Every area is also named with its size below, so colour is never the only cue.
@MainActor struct DiskBar: View {
    let areas: [(area: DiskArea, bytes: Int64)]
    let volume: VolumeSpace
    @State private var hovered: DiskArea?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GeometryReader { space in
                let shown = areas.filter { $0.bytes > 0 }
                let room = space.size.width - CGFloat(shown.count) * 2
                HStack(spacing: 2) {
                    ForEach(shown, id: \.area) { entry in
                        Rectangle().fill(entry.area.color)
                            .opacity(hovered == nil || hovered == entry.area ? 1 : 0.35)
                            .frame(width: max(3, room * CGFloat(entry.bytes) / CGFloat(max(volume.total, 1))))
                            .onHover { hovered = $0 ? entry.area : nil }
                            .help("\(entry.area.title): \(Format.bytes(entry.bytes))")
                    }
                    Rectangle().fill(.quaternary).help("Free: \(Format.bytes(volume.free))")
                }
            }
            .frame(height: 26).clipShape(RoundedRectangle(cornerRadius: 6))
            .animation(.easeOut(duration: 0.15), value: hovered)
            .accessibilityHidden(true)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(areas.filter { $0.bytes > 0 }, id: \.area) { entry in
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 3).fill(entry.area.color).frame(width: 12, height: 12)
                        Text(entry.area.title)
                        Text(Format.bytes(entry.bytes)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .onHover { hovered = $0 ? entry.area : nil }
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.callout)
        }
    }
}

/// What was found, list by list. Fills in while the scan runs.
@MainActor struct CategoryTable: View {
    private let model = AppModel.shared

    private struct Row: Identifiable { var category: HeadroomCore.Category; var total: Int64; var selected: Int64; var count: Int; var id: String { category.rawValue } }

    private var rows: [Row] {
        if model.phase == .scanning {
            return Dictionary(grouping: model.progress.found, by: \.category)
                .map { Row(category: $0, total: $1.reduce(0) { $0 + $1.bytes }, selected: 0, count: $1.count) }.sorted { $0.total > $1.total }
        }
        return model.itemsByCategory.filter { !$1.isEmpty }.map { category, items in
            Row(category: category, total: model.listed[category] ?? 0, selected: model.selectedByCategory[category] ?? 0, count: items.count)
        }.sorted { ($0.selected, $0.total) > ($1.selected, $1.total) }
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.phase == .scanning ? "Found so far" : "What you could clear").font(.headline)
                Text(explanation).font(.callout).foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Text(model.phase == .scanning ? "Results appear here as they're found." : "Nothing here needs clearing.")
                    .foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        Button { model.page = .category(row.category) } label: { label(row) }.buttonStyle(RowButton()).probe("row-\(row.category.rawValue)")
                        if row.id != rows.last?.id { Divider().padding(.leading, 44) }
                    }
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var explanation: String {
        if model.phase == .scanning { return "Sizes settle once the scan has finished and worked out what's shared." }
        return model.selection.isEmpty ? "Open a list to see what's in it."
            : "What's selected to begin with can be rebuilt or downloaded again. Open a list to change that."
    }

    private func label(_ row: Row) -> some View {
        HStack(spacing: 12) {
            Image(systemName: row.category.symbol).font(.title3).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.category.title).fontWeight(.medium)
                Text(row.category.summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 16)
            VStack(alignment: .trailing, spacing: 1) {
                if row.selected > 0 {
                    Text("\(Format.bytes(row.selected)) selected").fontWeight(.medium)
                    Text("of \(Format.bytes(row.total))").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(Format.bytes(row.total))
                    Text(Format.count(row.count, "item")).font(.callout).foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 9).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct RowButton: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(hovering || configuration.isPressed ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            .onHover { hovering = $0 }
    }
}

/// Stays on the overview until the Trash is dealt with, because nothing is freed before then.
@MainActor private struct TrashReminder: View {
    private let model = AppModel.shared
    let report: CleanReport
    var body: some View {
        let count = report.inTrash.count
        let title = Format.count(count, "item") + " from your last clean " + (count == 1 ? "is" : "are") + " in the Trash"
        Note(symbol: "trash", title: title, text: "\(count == 1 ? "It still takes" : "They still take") up \(about(model.waitingInTrash)) until the Trash is emptied.") {
            Button("Show Result") { model.isReviewing = true }.probe("show-result")
        }
    }
}

/// Things from cleans before this session's last one that are still taking up space.
@MainActor struct EarlierInTrash: View {
    private let model = AppModel.shared
    var body: some View {
        let cleans = model.earlierInTrash, count = cleans.reduce(0) { $0 + $1.inTrash.count }
        if count > 0 {
            let title = Format.count(count, "item") + " from " + (cleans.count == 1 ? "an earlier clean" : "earlier cleans") + (count == 1 ? " is" : " are") + " in the Trash"
            let space = cleans.reduce(0) { $0 + $1.space($1.inTrash) }
            Note(symbol: "trash", title: title, text: "\(count == 1 ? "It still takes" : "They still take") up \(about(space)) until the Trash is emptied.") {
                Button("Show History") { model.page = .history }.probe("show-history")
            }
        }
    }
}

/// A list while the scan is still running: names and sizes only.
@MainActor struct FoundSoFar: View {
    private let model = AppModel.shared
    let category: HeadroomCore.Category
    var body: some View {
        let found = model.progress.found.filter { $0.category == category }.sorted { $0.bytes > $1.bytes }
        List(found) { item in
            HStack {
                Text(Format.path(item.path)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(Format.bytes(item.bytes)).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .navigationTitle(category.title).navigationSubtitle("Still scanning. You can select items when it finishes.")
    }
}
