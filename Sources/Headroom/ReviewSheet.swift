import HeadroomCore
import SwiftUI

/// The only way anything gets removed: look through the list, then confirm.
@MainActor struct ReviewSheet: View {
    private let model = AppModel.shared
    var body: some View {
        VStack(spacing: 0) {
            switch model.stage {
            case .reviewing: Reviewing()
            case .cleaning(let done, let total): cleaning(done, total)
            case .finished: if let report = model.report { Finished(report: report) }
            }
        }
        .frame(width: 760, height: 580)
        .interactiveDismissDisabled()
    }

    private func cleaning(_ done: Int, _ total: Int) -> some View {
        VStack(spacing: 14) {
            Text("Removing \(Format.count(total, "item"))").font(.title2).fontWeight(.semibold)
            ProgressView(value: Double(done), total: Double(total)).frame(width: 320)
            Text("Each one is checked again first.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor private struct Reviewing: View {
    private let model = AppModel.shared
    @State private var acceptsPermanent = false

    var body: some View {
        let items = model.selectedItems
        let permanent = items.filter(\.removal.isPermanent)
        let trashed = items.filter { !$0.removal.isPermanent }
        let risky = trashed.filter { !$0.consequence.isReplaceable }
        let safe = trashed.filter(\.consequence.isReplaceable)

        VStack(alignment: .leading, spacing: 4) {
            Text("Review before anything is removed").font(.title2).fontWeight(.semibold)
            Text("Untick anything you want to keep. Removing \(items.count == 1 ? "this" : "these") frees \(about(model.selectedTotal)).")
                .foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(20)
        Divider()
        if items.isEmpty {
            ContentUnavailableView("Nothing selected", systemImage: "checkmark.circle", description: Text("Go back and tick the items you want to remove."))
        } else {
            // A plain stack, not a List: a List can open with its first row tucked under the section header.
            ScrollView { LazyVStack(alignment: .leading, spacing: 0) {
                group("Deleted permanently", "These can't go to the Trash. \(model.isReadOnly ? "" : "Their own tool deletes them and there's no undo.")", permanent)
                group("Can't be recreated, or the app can't tell", "They go to the Trash, so you can still get them back until you empty it.", risky)
                group("Can be rebuilt or downloaded again", "They go to the Trash, so you can still get them back until you empty it.", safe)
            }.padding(.bottom, 12) }.background(.background)
        }
        Divider()
        VStack(alignment: .leading, spacing: 12) {
            if !permanent.isEmpty {
                Toggle("Permanently delete \(permanent.count <= 2 ? permanent.map(\.name).joined(separator: " and ") : "the \(permanent.count) items at the top of the list"). This can't be undone.", isOn: $acceptsPermanent)
                    .toggleStyle(.checkbox).probe("accept-permanent")
                    // Agreeing covers the items listed at the time, not ones ticked afterwards.
                    .onChange(of: permanent.map(\.id)) { acceptsPermanent = false }
            }
            HStack {
                if !trashed.isEmpty {
                    Label("The space isn't freed until the Trash is emptied.", systemImage: "info.circle").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.finishReview() }.keyboardShortcut(.cancelAction).probe("cancel")
                Button(confirmTitle(trashed.count, permanent.count)) { model.clean(items) }
                    .buttonStyle(.borderedProminent).tint(permanent.isEmpty ? nil : .red)
                    .disabled(items.isEmpty || (!permanent.isEmpty && !acceptsPermanent) || model.isReadOnly)
                    .probe("confirm")
            }
            .controlSize(.large)
        }
        .padding(20)
    }

    private func confirmTitle(_ trash: Int, _ permanent: Int) -> String {
        if permanent == 0 { return "Move \(Format.count(trash, "Item")) to Trash" }
        if trash == 0 { return "Delete \(Format.count(permanent, "Item")) Permanently" }
        return "Move \(trash) to Trash and Delete \(permanent)"
    }

    @ViewBuilder private func group(_ title: String, _ explanation: String, _ items: [CleanItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(title) (\(items.count))").font(.headline)
                Text(explanation).font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 18).padding(.bottom, 6).padding(.horizontal, 20)
            ForEach(items) { item in
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 10) {
                        SelectBox(item: item)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Text(item.path.map { Format.path($0) } ?? item.consequenceDetail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 12)
                        ConsequenceLabel(consequence: item.consequence).font(.callout).frame(width: 180, alignment: .leading)
                        FreesLabel(item: item).frame(width: 92, alignment: .trailing)
                    }
                    .padding(.vertical, 7)
                }
                .padding(.horizontal, 20)
                .help(item.consequenceDetail)
            }
        }
    }
}

@MainActor private struct Finished: View {
    private let model = AppModel.shared
    let report: CleanReport
    @State private var confirmsDeletion = false

    private var waiting: Int { report.inTrash.count }
    private var restored: Int { report.outcomes.filter { $0.status == .putBack }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title2).fontWeight(.semibold)
                Text(explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            figures
            if waiting > 0 {
                HStack(spacing: 10) {
                    Button("Delete for Good…") { confirmsDeletion = true }.probe("delete-for-good")
                    Button("Open Trash") { model.openTrash() }
                    Button(waiting == 1 ? "Put It Back" : "Put All Back") { model.putBack(report.id) }.probe("put-back").help("Move everything from this clean back to where it was")
                    if model.isWorkingInTrash { ProgressView().controlSize(.small) }
                }
                .controlSize(.large).disabled(model.isWorkingInTrash)
            }
            if let problem = report.historyProblem {
                Label("This clean couldn't be saved to History. \(problem)", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if !report.problems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(Format.count(report.problems.count, "item")) \(report.problems.count == 1 ? "was" : "were") left alone").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(report.problems) { outcome in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(outcome.item.name)
                                    Text(reason(outcome)).font(.callout).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog("Delete \(Format.count(waiting, "item")) for good?", isPresented: $confirmsDeletion) {
            Button("Delete for Good", role: .destructive) { model.deleteForGood(report.id) }
        } message: { Text("You can't undo this. Anything else in your Trash is left alone.") }
        Divider()
        HStack {
            Spacer()
            Button("Done") { model.finishReview() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).controlSize(.large)
                .disabled(model.isWorkingInTrash).probe("done")
        }
        .padding(20)
    }

    private var title: String {
        if waiting > 0 { return "\(Format.count(waiting, "item")) moved to the Trash" }
        if restored > 0 { return "\(Format.count(restored, "item")) put back" }
        if report.deleted.isEmpty { return "Nothing was removed" }
        return "Freed \(Format.bytes(max(0, report.freed)))"
    }
    private var explanation: String {
        if waiting > 0 {
            let deleted = report.deleted.isEmpty ? "" : " \(Format.count(report.deleted.count, "item")) \(report.deleted.count == 1 ? "was" : "were") deleted permanently."
            return "\(waiting == 1 ? "It still takes" : "They still take") up space until the Trash is emptied. Until then you can put \(waiting == 1 ? "it" : "them") back, here or later from History.\(deleted)"
        }
        if restored > 0 {
            let back = restored == 1 ? "It's back where it was." : "They're back where they were."
            if report.deleted.isEmpty { return back }
            return "\(back) \(Format.count(report.deleted.count, "item")) had already been deleted permanently."
        }
        if report.deleted.isEmpty { return "The items below weren't safe to remove." }
        var text = "Measured from the free space on your disk before and after. The scan expected \(about(report.expected))."
        if let snapshots = model.result?.snapshots, snapshots > 0 {
            text += " Time Machine is keeping \(Format.count(snapshots, "local snapshot")), which can hold on to deleted files for up to a day."
        }
        return text
    }

    private var figures: some View {
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 8) {
            row("Free before", Format.bytes(report.freeBefore))
            row("Free now", Format.bytes(report.freeAfter))
            row("Actually freed", report.freed > 0 ? Format.bytes(report.freed) : "Nothing yet", strong: true)
            if waiting > 0 { row("Expected after emptying the Trash", about(report.expected)) }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
    private func row(_ title: String, _ value: String, strong: Bool = false) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(strong ? .semibold : .regular).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }
    private func reason(_ outcome: CleanOutcome) -> String {
        switch outcome.status { case .skipped(let why), .failed(let why): why; default: outcome.problem ?? "" }
    }
}
