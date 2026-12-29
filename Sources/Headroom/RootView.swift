import HeadroomCore
import SwiftUI

@MainActor struct RootView: View {
    private let model = AppModel.shared

    var body: some View {
        @Bindable var model = model
        Group {
            if model.phase == .welcome, model.page != .history { WelcomeView() } else {
                NavigationSplitView {
                    Sidebar().navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
                } detail: {
                    VStack(spacing: 0) {
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                        if model.phase == .ready, model.page != .history { SelectionBar() }
                    }
                    .toolbar { toolbar }
                }
            }
        }
        .sheet(isPresented: $model.isReviewing) { ReviewSheet() }
        // In a narrow window the list needs the room more than the details do. They can still be opened.
        .background { GeometryReader { g in
            Color.clear.onChange(of: g.size.width < 1180, initial: true) { _, narrow in model.showsInspector = !narrow }
        } }
    }

    @ViewBuilder private var detail: some View {
        if model.page == .history { HistoryView() } else if model.phase == .scanning, model.page != .overview {
            if case .category(let category) = model.page { FoundSoFar(category: category) } else { OverviewView() }
        } else {
            switch model.page ?? .overview {
            case .overview: OverviewView()
            case .folders: FoldersView()
            case .unseen: UnseenView()
            case .history: HistoryView()
            case .category(let category): CategoryView(category: category)
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if model.phase == .scanning {
                Button("Stop", systemImage: "stop.fill") { model.stopScan() }.help("Stop scanning").probe("stop")
            } else {
                Menu {
                    Button("Scan This Mac") { model.startScan() }
                    Button("Scan a Folder…") { model.chooseFolder() }
                } label: { Label(model.phase == .ready ? "Scan Again" : "Scan This Mac", systemImage: "arrow.clockwise") } primaryAction: {
                    model.startScan(model.result?.scope ?? .wholeMac)
                }
                .help("Scan again, or choose what to scan")
            }
        }
        if case .category = model.page, model.phase == .ready {
            ToolbarItem {
                Button("Details", systemImage: "sidebar.trailing") { model.showsInspector.toggle() }.help("Show or hide details").probe("details")
            }
        }
    }
}

@MainActor struct Sidebar: View {
    private let model = AppModel.shared

    var body: some View {
        @Bindable var model = model
        List(selection: $model.page) {
            Section {
                ForEach(places, id: \.page) { place in
                    Label(place.title, systemImage: place.symbol).tag(place.page).probe("nav-\(place.title)")
                }
            }
            ForEach(HeadroomCore.Category.groups, id: \.title) { group in
                let shown = group.categories.filter { size($0) != nil }
                if !shown.isEmpty {
                    Section(group.title) {
                        ForEach(shown) { category in
                            Label(category.title, systemImage: category.symbol)
                                .badge(Text(Format.bytes(size(category) ?? 0)).monospacedDigit())
                                .tag(Page.category(category))
                                .probe("nav-\(category.rawValue)")
                        }
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.itemsByCategory.count)
    }

    private var places: [(page: Page, title: String, symbol: String)] {
        var all: [(page: Page, title: String, symbol: String)] = [(.overview, "Overview", "internaldrive")]
        if model.phase == .ready {
            all.append((.folders, "Folders", "folder"))
            if !(model.result?.unseen.isEmpty ?? true) { all.append((.unseen, "Not scanned", "eye.slash")) }
        }
        all.append((.history, "History", "clock.arrow.circlepath"))
        return all
    }

    /// Nil hides the list, because the scan found nothing for it.
    private func size(_ category: HeadroomCore.Category) -> Int64? {
        if model.phase == .scanning {
            let sum = model.progress.found.filter { $0.category == category }.reduce(0) { $0 + $1.bytes }
            return sum > 0 ? sum : nil
        }
        guard let items = model.itemsByCategory[category], !items.isEmpty else { return nil }
        return model.listed[category] ?? 0
    }
}

/// Always in view, so it's clear what's selected and what that means.
@MainActor struct SelectionBar: View {
    private let model = AppModel.shared
    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                if model.selection.isEmpty {
                    Text("Nothing selected").fontWeight(.medium)
                    Text("Tick the items you want to remove.").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("\(Format.count(model.selection.count, "item")) selected").fontWeight(.medium)
                    Text("Frees \(about(model.selectedTotal)). You'll review everything first.")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer()
            if !model.selection.isEmpty { Button("Deselect All") { model.resetSelection(to: false) }.probe("deselect-all") }
            if model.selection != model.suggestedIDs, !model.suggestedIDs.isEmpty, model.report == nil {
                Button("Use Suggested") { model.resetSelection(to: true) }.probe("use-suggested")
                    .help("Select only things that can be rebuilt or downloaded again")
            }
            Button("Review…") { model.startReview() }
                .buttonStyle(.borderedProminent).disabled(model.selection.isEmpty).probe("review")
        }
        .controlSize(.large)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

@MainActor struct WelcomeView: View {
    private let model = AppModel.shared
    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 112, height: 112).accessibilityHidden(true)
            Text("See what's filling your disk").font(.largeTitle).fontWeight(.semibold).padding(.top, 14)
            Text("Headroom looks for things you can clear, tells you what each one is, and says what happens if you delete it.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440).padding(.top, 6)
            HStack(spacing: 12) {
                Button("Scan a Folder…") { model.chooseFolder() }.probe("welcome-folder")
                Button("Scan This Mac") { model.startScan() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).probe("welcome-scan")
            }
            .controlSize(.extraLarge).padding(.top, 24)
            Text("Scanning only reads. Nothing is removed until you've reviewed it, and nothing leaves this Mac.")
                .font(.callout).foregroundStyle(.secondary).padding(.top, 14)
            if !model.records.isEmpty, model.earlierInTrash.isEmpty {
                Button("See Past Cleans") { model.page = .history }.buttonStyle(.link).padding(.top, 10).probe("welcome-history")
            }
            Spacer()
            EarlierInTrash().frame(maxWidth: 660).padding(.bottom, model.hasFullDiskAccess ? 28 : 12)
            if !model.hasFullDiskAccess {
                Note(symbol: "lock", title: "Headroom can see more with Full Disk Access",
                     text: "It works without it, but macOS keeps it out of places such as the Trash and app containers. In System Settings, open Privacy & Security, then Full Disk Access, and turn on Headroom.") {
                    Button("Open Settings") { model.openPrivacySettings() }
                }
                .frame(maxWidth: 660).padding(.bottom, 28)
            }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor struct SettingsView: View {
    private let model = AppModel.shared
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Picker("Suggest project files when untouched for", selection: $model.options.projectIdleDays) {
                    Text("1 month").tag(30); Text("2 months").tag(60); Text("3 months").tag(90); Text("6 months").tag(180)
                }
                Picker("List downloads older than", selection: $model.options.downloadIdleDays) {
                    Text("1 month").tag(30); Text("3 months").tag(90); Text("6 months").tag(180); Text("1 year").tag(365)
                }
            }
            Section {
                Picker("Call a file large from", selection: $model.options.largeFileBytes) {
                    Text("50 MB").tag(Int64(50_000_000)); Text("100 MB").tag(Int64(100_000_000)); Text("500 MB").tag(Int64(500_000_000)); Text("1 GB").tag(Int64(1_000_000_000))
                }
                Picker("List it when not opened for", selection: $model.options.largeFileIdleDays) {
                    Text("3 months").tag(90); Text("6 months").tag(180); Text("1 year").tag(365); Text("2 years").tag(730)
                }
            } footer: {
                Text("Changes apply to your next scan.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).frame(width: 460).fixedSize()
    }
}
