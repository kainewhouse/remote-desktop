import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import ServiceManagement
import RDKit

/// UI state for the menu-bar panel. Main thread only.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let identity = IdentityStore()
    let pairing = PairingManager()
    let server: HostServer

    @Published private(set) var listenerStatus: ListenerStatus = .starting
    @Published private(set) var clients: [ConnectedClient] = []
    @Published private(set) var addresses: [HostAddress] = []
    @Published private(set) var screenRecordingGranted = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var pairedDevices: [PairedDevice] = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var launchAtLoginError: String?

    var hostName: String { server.hostName }

    private var timer: Timer?
    private var tick = 0
    private var started = false

    private init() {
        server = HostServer(identity: identity, pairing: pairing)
        pairedDevices = identity.devices
    }

    func start() {
        guard !started else { return }
        started = true
        Displays.refreshNames()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            Displays.refreshNames()
        }
        identity.onChange = { [weak self] in
            DispatchQueue.main.async { self?.pairedDevices = self?.identity.devices ?? [] }
        }
        server.onStatus = { [weak self] in self?.listenerStatus = $0 }
        server.onClients = { [weak self] in self?.clients = $0 }
        server.start()
        refresh(full: true)
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick += 1
                self.refresh(full: self.tick % 3 == 0)
            }
        }

        if let code = ProcessInfo.processInfo.environment["RD_DEBUG_PAIR_CODE"],
           code.count == 6, code.allSatisfy(\.isNumber) {
            Log.pairing.notice("RD_DEBUG_PAIR_CODE set: opening pairing window with fixed code")
            pairing.open(fixedCode: code)
        }
    }

    /// Permissions every call; addresses and login-item state when `full`.
    func refresh(full: Bool = true) {
        let sr = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        if sr != screenRecordingGranted { screenRecordingGranted = sr }
        if ax != accessibilityGranted { accessibilityGranted = ax }
        if full {
            let addrs = HostNames.addresses()
            if addrs != addresses { addresses = addrs }
            let login = SMAppService.mainApp.status == .enabled
            if login != launchAtLogin { launchAtLogin = login }
        }
    }

    // MARK: Actions

    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            openSettings("Privacy_ScreenCapture")
        }
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            openSettings("Privacy_Accessibility")
        }
    }

    private func openSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func startPairing() { pairing.open() }
    func cancelPairing() { pairing.close() }

    func forgetAllDevices() {
        identity.forgetAllDevices()
        server.disconnectAll()
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLoginError = nil
        } catch {
            Log.app.error("Launch at login change failed: \(error.localizedDescription, privacy: .public)")
            launchAtLoginError = error.localizedDescription
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func copyToPasteboard(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func relaunch() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
