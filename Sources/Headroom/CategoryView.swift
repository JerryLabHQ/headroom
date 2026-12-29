import HeadroomCore
import SwiftUI

/// One list of things that could be removed.
@MainActor struct CategoryView: View {
    private let model = AppModel.shared
    let category: HeadroomCore.Category
    @State private var sort = [KeyPathComparator(\CleanItem.shownSize, order: .reverse)]
    @State private var search = ""

    private var items: [CleanItem] {
        let all = model.itemsByCategory[category] ?? []
        let matching = search.isEmpty ? all : all.filter { item in
            [item.name, item.owner.name, item.path ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
        }
        return matching.sorted(using: sort)
    }

    var body: some View {
        let items = items
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                // No fixedSize here: it would make the whole window's content as tall as this text at its narrowest.
                Text(category.summary).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 20)
                if model.selectedByCategory[category] ?? 0 > 0 {
                    Text("\(Format.bytes(model.selectedByCategory[category] ?? 0)) selected").fontWeight(.medium).monospacedDigit().layoutPriority(1)
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            Divider()
            HStack(spacing: 0) {
                table(items).overlay {
                    if items.isEmpty {
                        if search.isEmpty { ContentUnavailableView("Nothing left here", systemImage: category.symbol, description: Text("Scan again to look for more.")) }
                        else { ContentUnavailableView.search(text: search) }
                    }
                }
                if model.showsInspector {
                    Divider()
                    ItemDetails(item: model.item(model.highlighted)).frame(width: 280).background(.background.secondary)
                }
            }
        }
        .navigationTitle(category.title)
        .navigationSubtitle(Format.count(model.itemsByCategory[category]?.count ?? 0, "item"))
        .searchable(text: $search, prompt: "Name, project or app")
        .onAppear(perform: highlightFirst)
        .onChange(of: category) { search = ""; highlightFirst() }
    }

    private func highlightFirst() {
        if model.item(model.highlighted)?.category != category { model.highlighted = items.first?.id }
    }

    private func table(_ items: [CleanItem]) -> some View {
        @Bindable var model = model
        return Table(items, selection: $model.highlighted, sortOrder: $sort) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { item in
                HStack(spacing: 10) {
                    SelectBox(item: item)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Text(item.inUseBy.map { "In use by \($0)" } ?? item.path.map { Format.path($0) } ?? item.what)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.vertical, 3)
                .help(item.path ?? item.name)
            }
            .width(min: 150)
            TableColumn("Belongs to", value: \.owner.name, comparator: .localizedStandard) { item in
                Text(item.owner.name).lineLimit(1).truncationMode(.middle).help(item.owner.name).foregroundStyle(item.owner.kind == .unknown ? .secondary : .primary)
            }
            .width(100)
            TableColumn("Last used", value: \.lastUsedSort) { item in
                Text(item.lastUsedText).foregroundStyle(.secondary).help(item.lastUsedDetail).lineLimit(1)
            }
            .width(92)
            TableColumn("If you delete it", value: \.consequence.rawValue) { item in ConsequenceLabel(consequence: item.consequence) }
                .width(150)
            TableColumn("Frees", value: \.shownSize) { item in
                FreesLabel(item: item).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 6)
            }
            .width(90)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .onKeyPress(.space) {
            guard let item = model.item(model.highlighted) else { return .ignored }
            model.toggle(item); return .handled
        }
        .contextMenu(forSelectionType: CleanItem.ID.self) { ids in
            if let item = model.item(ids.first) {
                if item.isSelectable { Button(model.selection.contains(item.id) ? "Deselect" : "Select") { model.toggle(item) } }
                if let path = item.path {
                    Button("Show in Finder") { model.showInFinder(path) }
                    Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
                }
                Divider()
            }
            Button("Select Suggested in This List") { model.resetSelection(in: category, to: true) }
            Button("Deselect All in This List") { model.resetSelection(in: category, to: false) }
        } primaryAction: { ids in
            if let path = model.item(ids.first)?.path { model.showInFinder(path) }
        }
    }
}

/// What something frees, and how much of it is shared with copies elsewhere.
struct SharedSize: View {
    let onDisk: Int64, frees: Int64
    var body: some View {
        let isShared = CleanItem.sharesStorage(onDisk: onDisk, frees: frees), shared = Format.bytes(onDisk - frees)
        VStack(alignment: .trailing, spacing: 1) {
            Text(Format.bytes(frees))
            if isShared { Text("\(shared) shared").font(.caption).foregroundStyle(.secondary) }
        }
        .monospacedDigit().lineLimit(1)
        .help(isShared ? "It takes up \(Format.bytes(onDisk)), but \(shared) of that is shared with copies elsewhere. That part comes back when the last copy goes." : "")
    }
}

struct FreesLabel: View {
    let item: CleanItem
    var body: some View {
        if case .notOffered = item.removal {
            VStack(alignment: .trailing, spacing: 1) {
                Text(Format.bytes(item.onDisk)).foregroundStyle(.secondary)
                Text("size only").font(.caption).foregroundStyle(.tertiary)
            }
            .monospacedDigit().lineLimit(1).help("This is how much it takes up. Headroom won't delete it.")
        } else { SharedSize(onDisk: item.onDisk, frees: item.frees) }
    }
}

@MainActor struct SelectBox: View {
    private let model = AppModel.shared
    let item: CleanItem
    var body: some View {
        if item.isSelectable {
            Toggle("Select \(item.name)", isOn: Binding(get: { model.selection.contains(item.id) }, set: { _ in model.toggle(item) }))
                .toggleStyle(.checkbox).labelsHidden().probe("box-\(item.id)")
        } else {
            Image(systemName: item.inUseBy == nil ? "info.circle" : "lock.fill").foregroundStyle(.tertiary).frame(width: 14)
                .help(item.whyNotSelectable ?? "").accessibilityLabel(item.whyNotSelectable ?? "Can't be selected")
        }
    }
}

extension CleanItem {
    var shownSize: Int64 { if case .notOffered = removal { onDisk } else { frees } }
    var lastUsedSort: Date { lastUsed.date ?? .distantPast }
    var lastUsedText: String {
        guard let date = lastUsed.date else { return "Not recorded" }
        return Format.age(date)
    }
    var lastUsedDetail: String {
        guard let date = lastUsed.date else { return "There's no record of when it was last used." }
        return "\(lastUsed.label) \(date.formatted(date: .abbreviated, time: .omitted))"
    }
    var whyNotSelectable: String? {
        if let inUseBy { return "In use by \(inUseBy), so it can't be removed now." }
        if case .notOffered(let reason) = removal { return reason }
        return nil
    }
}

/// Everything known about one item, in full sentences.
@MainActor struct ItemDetails: View {
    private let model = AppModel.shared
    let item: CleanItem?

    var body: some View {
        if let item {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.title3).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                        Text(item.what).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let reason = item.whyNotSelectable {
                        fact("Can't be selected", [reason, item.removal.isPermanent ? item.note : nil].compactMap { $0 }.joined(separator: " "), symbol: item.inUseBy == nil ? "info.circle" : "lock.fill")
                    } else if let note = item.note, !item.suggested {
                        fact("Not selected for you", note, symbol: "hand.raised")
                    }
                    fact("If you delete it", "\(item.consequence.title). \(item.consequenceDetail)", symbol: item.consequence.symbol, tint: item.consequence.tint)
                    fact("Belongs to", item.owner.kind == .unknown ? "The app can't tell." : item.owner.name, symbol: "tag")
                    fact(item.lastUsed.date == nil ? "Last used" : item.lastUsed.label,
                         item.lastUsed.date.map { "\($0.formatted(date: .long, time: .omitted)) (\(Format.age($0).lowercased()))" } ?? "There's no record of it.", symbol: "clock")
                    fact("Space", space(item), symbol: "internaldrive")
                    if let path = item.path {
                        fact("Where", Format.path(path), symbol: "folder")
                        Button("Show in Finder") { model.showInFinder(path) }
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        } else {
            Text("Click an item to see what it is.").foregroundStyle(.secondary).padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func space(_ item: CleanItem) -> String {
        if case .notOffered = item.removal { return "Takes up \(Format.bytes(item.onDisk))." }
        if item.sharesStorage {
            return "Takes up \(Format.bytes(item.onDisk)), but deleting only this frees about \(Format.bytes(item.frees)). The rest is shared with copies elsewhere and comes back when the last copy goes."
        }
        return "Deleting it frees about \(Format.bytes(item.frees))\(item.removal.isPermanent ? "" : ", once the Trash is emptied")."
    }

    private func fact(_ title: String, _ text: String, symbol: String, tint: Color = .secondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout).foregroundStyle(.secondary)
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

