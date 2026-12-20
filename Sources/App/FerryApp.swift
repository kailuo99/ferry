import AppKit
import SwiftUI

@MainActor
final class FerryDelegate: NSObject, NSApplicationDelegate {
    let hub = Hub()
    let updates = AppUpdates()
    private var pendingWindow = false
    var openMain: OpenWindowAction? {
        didSet { if pendingWindow { present() } }
    }

    private func present() {
        guard let openMain else { pendingWindow = true; return }
        pendingWindow = false
        openMain(id: "main")
        NSApp.activate()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Read the launch event here, before returning to the event loop.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        hub.start()
        if !login { present() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        if !visible { present() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .installing = updates.state { return .terminateCancel }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        updates.dismiss()
    }
}

@main
struct FerryApp: App {
    @NSApplicationDelegateAdaptor(FerryDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    private var hub: Hub { delegate.hub }

    var body: some Scene {
        Window("轻渡 NTFS", id: "main") {
            MainWindow(hub: hub, updates: delegate.updates)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // Leave window dragging to the title bar, away from the inline controls.
        .windowBackgroundDragBehavior(.disabled)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("复制并校验…") { hub.choose() }.keyboardShortcut("o")
                    .disabled(!hub.canAddFiles)
                Button("刷新磁盘") { hub.refresh() }.keyboardShortcut("r")
            }
        }
        MenuBarExtra {
            QuickMenu(hub: hub, updates: delegate.updates)
        } label: {
            Image(systemName: hub.active == nil ? "externaldrive" : "externaldrive.badge.timemachine")
                .accessibilityLabel("轻渡 NTFS")
        }
        .onChange(of: ObjectIdentifier(delegate), initial: true) {
            delegate.openMain = openWindow
        }
    }
}

struct QuickMenu: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var hub: Hub
    let updates: AppUpdates
    func present() {
        hub.refresh()
        openWindow(id: "main")
        NSApp.activate()
    }
    var body: some View {
        if hub.drives.isEmpty { Text(hub.loadID == 0 ? String(localized: "正在查找磁盘…") : String(localized: "未连接 NTFS 磁盘")) }
        ForEach(hub.drives) { disk in
            Button {
                hub.openDrive(disk)
            } label: {
                Label("\(disk.label)  ·  \(disk.accessTitle)", systemImage: "folder")
            }.disabled(hub.opening || hub.activity == .repairing || hub.activity == .updating || hub.changingDrive != nil)
            Button(String(localized: "安全弹出 \(disk.label)")) { hub.change(disk, eject: true) }
                .disabled(hub.busy || hub.opening || hub.preview != nil)
        }
        Divider()
        if let p = hub.progress {
            Text(String(localized: "已完成 \(Int(p.fraction * 100))%"))
            Button("暂停传输", action: hub.pause)
        }
        Button("打开轻渡 NTFS", action: present)
        Button(updates.canCheck ? String(localized: "检查更新…") : String(localized: "查看更新…")) {
            present()
            updates.check()
        }.disabled(hub.activity == .updating)
        Button("退出轻渡") { NSApp.terminate(nil) }.keyboardShortcut("q").disabled(hub.busy)
    }
}
