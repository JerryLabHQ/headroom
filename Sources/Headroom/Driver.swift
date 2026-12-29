import SwiftUI

#if DRIVER
import HeadroomCore

/// Clicks through the app from a script and photographs its windows. Only in builds made with
/// HEADROOM_DRIVER=1; the normal app contains none of this.
///
/// Clicks are ordinary mouse events sent through the window, so they exercise the same path as a real click.
@MainActor
final class Driver {
    static let shared = Driver()
    private final class Weak { weak var view: NSView?; init(_ v: NSView) { view = v } }
    private var probes: [String: Weak] = [:]
    private var started = false
    private weak var model: AppModel?
    func register(_ id: String, _ view: NSView) { probes[id] = Weak(view) }

    private func log(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }

    func run(_ model: AppModel) async {
        guard !started, let file = ProcessInfo.processInfo.environment["HEADROOM_SCRIPT"],
              let script = try? String(contentsOfFile: file, encoding: .utf8) else { return }
        started = true; self.model = model
        looksActive()
        for line in script.split(separator: "\n").map(String.init) where !line.hasPrefix("#") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let argument = parts.count > 1 ? parts[1] : ""
            switch parts[0] {
            case "docker": model.adjustEnvironment = { $0.docker = DockerTool(unchecked: argument) }
            case "readonly": model.isReadOnly = true
            case "folder": model.startScan(.folder(argument))
            case "mac": model.isReadOnly = true; model.startScan()
            case "watch": watch()
            case "longest-pause": log(String(format: "longest pause on the main thread: %.0f ms", longest * 1000)); longest = 0
            case "ready": while model.phase != .ready { try? await Task.sleep(for: .milliseconds(100)) }
            case "wait": try? await Task.sleep(for: .milliseconds(Int(argument) ?? 500))
            case "appearance": NSApp.appearance = NSAppearance(named: argument == "dark" ? .darkAqua : .aqua)
            case "size":
                let n = argument.split(separator: " ").compactMap { Double($0) }
                main?.setContentSize(NSSize(width: n[0], height: n[1]))
            case "click": await click(argument)
            case "clickat": let n = argument.split(separator: " ").compactMap { Double($0) }; if let w = main { await click(at: NSPoint(x: n[0], y: n[1]), in: w); log("clickat \(argument) page \(String(describing: model.page))") }
            case "press": press(argument)
            case "settings": if let menu = NSApp.mainMenu?.items.first?.submenu, let i = menu.items.firstIndex(where: { $0.title.hasPrefix("Settings") }) { menu.performActionForItem(at: i) }
            case "shot": try? await Task.sleep(for: .milliseconds(700)); shoot(argument)
            case "report":
                if let r = model.report {
                    log("report: expected \(r.expected) freed \(r.freed) before \(r.freeBefore) after \(r.freeAfter)")
                    for o in r.outcomes { log("  \(o.item.name): \(o.status)") }
                }
            case "state":
                log("state: \(model.phase) selected \(model.selection.count) frees \(model.selectedTotal) items \(model.itemsByCategory.values.reduce(0) { $0 + $1.count }) duration \(model.result?.duration ?? 0) fda \(model.hasFullDiskAccess)")
            case "top":
                for i in (model.result?.items ?? []).filter({ $0.path != nil }).sorted(by: { $0.onDisk > $1.onDisk }).prefix(Int(argument) ?? 10) { log("top\t\(i.onDisk)\t\(i.frees)\t\(i.path!)") }
            case "du":
                // Runs du itself, with the access this copy was given, because the shell driving it may have less.
                for i in (model.result?.items ?? []).filter({ $0.path != nil }).sorted(by: { $0.onDisk > $1.onDisk }).prefix(Int(argument) ?? 10) {
                    let du = Process(), out = Pipe()
                    du.executableURL = URL(fileURLWithPath: "/usr/bin/du"); du.arguments = ["-skxP", i.path!]
                    du.standardOutput = out; du.standardError = FileHandle.nullDevice
                    try? du.run()
                    let text = await Task.detached { String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
                    log("du\t\(i.onDisk)\t\((Int64(text.split(separator: "\t").first ?? "") ?? -1) * 1024)\t\(i.frees)\t\(i.category.rawValue)\t\(i.path!)")
                }
            case "quit": NSApp.terminate(nil)
            default: log("unknown step \(line)")
            }
        }
    }

    private var longest = 0.0
    /// Notes the longest time the main thread was too busy to respond.
    private func watch() {
        Task { @MainActor in
            var last = ProcessInfo.processInfo.systemUptime
            while true {
                try? await Task.sleep(for: .milliseconds(5))
                let now = ProcessInfo.processInfo.systemUptime
                longest = max(longest, now - last - 0.005); last = now
            }
        }
    }

    private var main: NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == "main" } ?? NSApp.windows.first { $0.isVisible } }

    private func click(_ id: String) async {
        for _ in 0..<40 where probes[id]?.view?.window == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let view = probes[id]?.view, let window = view.window else { log("click \(id): NOT FOUND"); return }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        await click(at: point, in: window)
        log("click \(id)")
    }

    private func click(at point: NSPoint, in window: NSWindow) async {
        // The app stays in the background while it's driven, where macOS spends the first click on bringing a
        // window forward. Accept it, so the click does what it would do in a window that's already in front.
        if let hit = window.contentView?.superview?.hitTest(point) {
            let yes: @convention(block) (AnyObject, NSEvent?) -> Bool = { _, _ in true }
            class_replaceMethod(type(of: hit), #selector(NSView.acceptsFirstMouse(for:)), imp_implementationWithBlock(yes), "c@:@")
        }
        if ProcessInfo.processInfo.environment["HEADROOM_TRACE"] != nil {
            var v = window.contentView?.superview?.hitTest(point); var chain: [String] = []
            while let x = v, chain.count < 7 { chain.append("\(type(of: x)) \(x.convert(x.bounds, to: nil))"); v = x.superview }
            log("  hits " + chain.joined(separator: "\n    < "))
        }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                NSApp.postEvent(e, atStart: false)
            }
        }
        try? await Task.sleep(for: .milliseconds(450))
    }

    /// Presses a button in a system dialog, which has no probe.
    private func press(_ title: String) {
        func find(_ v: NSView) -> NSButton? {
            if let b = v as? NSButton, b.title == title { return b }
            for s in v.subviews { if let b = find(s) { return b } }
            return nil
        }
        for window in NSApp.windows { if let v = window.contentView, let b = find(v) { b.performClick(nil); log("press \(title)"); return } }
        log("press \(title): NOT FOUND")
    }

    private func shoot(_ name: String) {
        let folder = ProcessInfo.processInfo.environment["HEADROOM_SHOTS"] ?? NSTemporaryDirectory()
        // orderedWindows leaves out dialogs, so they're added in front.
        let windows = NSApp.orderedWindows, dialogs = NSApp.windows.filter { w in !windows.contains { $0 === w } }
        let ids = (dialogs + windows).filter { $0.isVisible && $0.frame.width > 100 }.map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
        var values = ids
        guard let array = CFArrayCreate(nil, &values, values.count, nil),
              let image = CGImage(windowListFromArrayScreenBounds: .null, windowArray: array, imageOption: [.bestResolution, .boundsIgnoreFraming]) else { log("shot \(name): FAILED"); return }
        let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        try? data?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
        log("shot \(name) \(image.width)x\(image.height)")
    }

    /// Draws windows as if they were in front, without taking focus from whatever the person is doing.
    private func looksActive() {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for name in ["isKeyWindow", "isMainWindow", "hasKeyAppearance", "hasMainAppearance", "_hasActiveAppearance", "_hasActiveControls"] {
            if let m = class_getInstanceMethod(NSWindow.self, Selector((name))) { method_setImplementation(m, imp_implementationWithBlock(yes)) }
        }
    }
}

private struct ProbeView: NSViewRepresentable {
    let id: String
    final class V: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    func makeNSView(context: Context) -> V { let v = V(); Driver.shared.register(id, v); return v }
    func updateNSView(_ v: V, context: Context) { Driver.shared.register(id, v) }
}
extension View { func probe(_ id: String) -> some View { background(ProbeView(id: id)) } }
#else
extension View { @inline(__always) func probe(_ id: String) -> some View { self } }
#endif
