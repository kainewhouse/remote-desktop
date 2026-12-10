import SwiftUI
import RDKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            Log.app.notice("Remote Desktop Host launching")
            AppModel.shared.start()
            // The menu-bar icon can be hidden behind the notch, so also show a regular window.
            showWindow()
        }
    }

    /// Re-opening the app (Spotlight, Finder, `open`) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showWindow() }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @MainActor func showWindow() {
        if window == nil {
            let model = AppModel.shared
            let hosting = NSHostingController(rootView: MenuView(model: model, pairing: model.pairing))
            let w = NSWindow(contentViewController: hosting)
            w.title = "Remote Desktop Host"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@main
struct HostApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model, pairing: model.pairing)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}
