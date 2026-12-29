import HeadroomCore
import SwiftUI

/// Every past clean: what went, when, how much space it gave back, and a way to undo it while that's still possible.
@MainActor struct HistoryView: View {
    private let model = AppModel.shared
    @State private var open: Set<CleanRecord.ID> = []
    @State private var hasChosenOpen = false
    @State private var deleting: CleanRecord?
    @State private var confirmsClearing = false

    /// The newest clean starts open, along with a few that can still be undone. After that it's up to the person,
    /// so nothing folds shut just because its last item was put back.
    private func chooseOpen() {
        guard !hasChosenOpen, !model.records.isEmpty else { return }
        hasChosenOpen = true
        open = Set(model.records.prefix(1).map(\.id) + model.records.filter { !$0.inTrash.isEmpty }.prefix(3).map(\.id))
    }

    var body: some View {
        Group {
            if model.records.isEmpty, model.unreadableRecords == 0 {
                ContentUnavailableView("No cleans yet", systemImage: "clock.arrow.circlepath",
                                       description: Text("Each time you clean, what was removed is listed here, so you can put it back later."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        summary
                        ForEach(model.records) { record in
                            CleanCard(record: record, isOpen: Binding(get: { open.contains(record.id) }, set: { show in
                                if show { open.insert(record.id) } else { open.remove(record.id) }
                            }), delete: { deleting = record })
                        }
                        if model.unreadableRecords > 0 {
                            Note(symbol: "exclamationmark.triangle", title: "\(Format.count(model.unreadableRecords, "clean")) couldn't be read",
                                 text: "The saved list is damaged, or a newer version of Headroom wrote it.")
                        }
                    }
                    .padding(.horizontal, 28).padding(.vertical, 24)
                    .frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
                }
            }
        }
        .onChange(of: model.records.count, initial: true) { chooseOpen() }
        .navigationTitle("History").navigationSubtitle(model.records.isEmpty ? "" : Format.count(model.records.count, "clean"))
        .confirmationDialog("Delete \(Format.count(deleting?.inTrash.count ?? 0, "item")) for good?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { record in
            Button("Delete for Good", role: .destructive) { model.deleteForGood(record.id) }
        } message: { record in
            Text("They're from \(CleanCard.when(record.date, startsSentence: false)). You can't undo this. Anything else in your Trash is left alone.")
        }
        .confirmationDialog("Clear the history?", isPresented: $confirmsClearing) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
        } message: {
            let waiting = model.records.reduce(0) { $0 + $1.inTrash.count }
            Text("This only clears the list. No files are deleted."
                 + (waiting > 0 ? " Headroom won't be able to put back the \(Format.count(waiting, "item")) still in the Trash." : ""))
        }
    }

    private var summary: some View {
        let freed = model.records.reduce(0) { $0 + $1.space($1.deleted) }
        let isAtLeast = model.records.contains { $0.isAtLeast($0.deleted) }
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(freed > 0 ? "Freed \(isAtLeast ? "at least " + Format.bytes(freed) : about(freed)) so far" : "Nothing freed yet").font(.title2).fontWeight(.semibold).monospacedDigit()
                Text("You can put things back for as long as they're in the Trash.").foregroundStyle(.secondary)
            }
            Spacer(minLength: 20)
            Button("Clear History…") { confirmsClearing = true }.disabled(model.isWorkingInTrash).probe("clear-history")
        }
    }
}

@MainActor private struct CleanCard: View {
    private let model = AppModel.shared
    let record: CleanRecord
    @Binding var isOpen: Bool
    let delete: () -> Void
    @State private var extra = 0
    /// Long lists start short, unless that would hide only a few.
    private var limit: Int { record.entries.count <= 12 ? 12 : 8 + extra }

    private var isBusy: Bool { model.workingOn == record.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button { isOpen.toggle() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 12)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.when(record.date)).fontWeight(.semibold)
                            Text(state).font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).probe("clean-\(index)")
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                if isBusy { ProgressView().controlSize(.small) }
                if !record.inTrash.isEmpty {
                    HStack(spacing: 8) {
                        if record.inTrash.contains(where: \.canBePutBack) {
                            Button(record.inTrash.count == 1 ? "Put It Back" : "Put All Back") { model.putBack(record.id) }.probe("history-put-back-\(index)")
                        }
                        Button("Delete for Good…", action: delete).probe("history-delete-\(index)")
                    }
                    .disabled(model.isWorkingInTrash)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            if isOpen {
                ForEach(record.entries.prefix(limit)) { entry in
                    Divider().padding(.leading, 46)
                    EntryRow(entry: entry, isOnlyOne: record.inTrash.count == 1) { model.putBack(record.id, only: entry.id) }
                }
                if record.entries.count > limit {
                    Divider().padding(.leading, 46)
                    Button("Show \(min(100, record.entries.count - limit)) More") { extra += 100 }.buttonStyle(.link)
                        .padding(.leading, 46).padding(.vertical, 9)
                }
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var index: Int { model.records.firstIndex { $0.id == record.id } ?? 0 }

    /// What's become of it, such as "3 items in the Trash, still taking up about 172 MB".
    private var state: String {
        let waiting = record.inTrash, deleted = record.deleted, restored = record.restored
        var parts: [String] = []
        if !waiting.isEmpty { parts.append("\(Format.count(waiting.count, "item")) in the Trash, still taking up \(amount(waiting))") }
        if !deleted.isEmpty { parts.append("\(Format.count(deleted.count, "item")) deleted, which freed \(amount(deleted))") }
        if !restored.isEmpty { parts.append("\(Format.count(restored.count, "item")) put back") }
        return parts.joined(separator: ". ")
    }

    private func amount(_ some: [CleanRecord.Entry]) -> String {
        record.isAtLeast(some) ? "at least " + Format.bytes(record.space(some)) : about(record.space(some))
    }

    static func when(_ date: Date, startsSentence: Bool = true) -> String {
        let time = date.formatted(date: .omitted, time: .shortened), calendar = Calendar.current
        if calendar.isDateInToday(date) { return "\(startsSentence ? "Today" : "today") at \(time)" }
        if calendar.isDateInYesterday(date) { return "\(startsSentence ? "Yesterday" : "yesterday") at \(time)" }
        return "\(date.formatted(date: .long, time: .omitted)) at \(time)"
    }
}

@MainActor private struct EntryRow: View {
    private let model = AppModel.shared
    let entry: CleanRecord.Entry
    let isOnlyOne: Bool
    let putBack: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.category?.symbol ?? "doc").foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name).lineLimit(1).truncationMode(.middle)
                Text(entry.path.map { Format.path($0) } ?? entry.category?.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let problem = entry.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                }
            }
            Spacer(minLength: 12)
            if entry.canBePutBack, !isOnlyOne {
                Button("Put Back", action: putBack).controlSize(.small).disabled(model.isWorkingInTrash).probe("put-back-\(entry.name)")
            }
            Text(state).foregroundStyle(.secondary).lineLimit(1).frame(width: 100, alignment: .leading)
            SharedSize(onDisk: entry.onDisk, frees: entry.frees).frame(width: 96, alignment: .trailing)
        }
        .padding(.leading, 14).padding(.trailing, 14).padding(.vertical, 7)
        .contentShape(Rectangle())
        .help(entry.path ?? entry.name)
        .contextMenu {
            if let place { Button("Show in Finder") { model.showInFinder(place) } }
            if let path = entry.path {
                Button("Copy Original Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(path, forType: .string) }
            }
        }
    }

    /// Where it is now, if it still exists.
    private var place: String? {
        switch entry.status { case .trashed(let path): path; case .putBack: entry.path; default: nil }
    }
    private var state: String {
        switch entry.status {
        case .trashed: entry.isPartlyDeleted ? "Partly deleted" : "In the Trash"
        case .putBack: "Put back"
        default: "Deleted"
        }
    }
}
