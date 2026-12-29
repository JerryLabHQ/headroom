import HeadroomCore
import SwiftUI

@main
struct HeadroomApp: App {
    private let model = AppModel.shared
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Headroom", id: "main") {
            RootView()
                .frame(minWidth: 940, minHeight: 560)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.becameActive() }
                .task { model.loadHistory() }
                #if DRIVER
                .task { await Driver.shared.run(model) }
                #endif
        }
        .defaultSize(width: 1300, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan This Mac") { model.startScan() }.keyboardShortcut("r").disabled(model.isReviewing)
                Button("Scan a Folder…") { model.chooseFolder() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model.isReviewing)
                Button("Stop Scanning") { model.stopScan() }.keyboardShortcut(".").disabled(model.phase != .scanning)
                Divider()
                Button("Review Selected Items…") { model.startReview() }
                    .keyboardShortcut(.return).disabled(model.phase != .ready || model.selection.isEmpty || model.isReviewing)
            }
            CommandGroup(after: .sidebar) {
                Button("Overview") { model.page = .overview }.keyboardShortcut("1")
                Button("Folders") { model.page = .folders }.keyboardShortcut("2").disabled(model.phase != .ready)
                Button("History") { model.page = .history }.keyboardShortcut("3")
                Button(model.showsInspector ? "Hide Details" : "Show Details") { model.showsInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
            }
        }
        Settings { SettingsView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
