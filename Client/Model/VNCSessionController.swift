import Foundation
import Network
import CoreGraphics
import RDKit

/// One live Screen Sharing (VNC/RFB) session with a Mac: connect (racing endpoints), sign in,
/// receive framebuffer updates, reconnect with backoff. A fresh `RFBClient` is made per connection.
/// Public API and callbacks are main-thread only, except `onFrameUpdate` (called on the client's queue).
/// `@unchecked Sendable`: state is main-thread confined; background work only hops back via `DispatchQueue.main`.
final class VNCSessionController: RemoteSession, @unchecked Sendable {
    private(set) var host: SavedHost
    private(set) var state: SessionState = .connecting { didSet { if state != oldValue { onStateChange?(state) } } }
    private(set) var stats = SessionStats(rateUnit: "upd/s")
    private(set) var serverInfo: RFBClient.ServerInfo?
    private(set) var cursor: RemoteCursor?

    var onStateChange: ((SessionState) -> Void)?
    var onBanner: ((String) -> Void)?
    var onStats: ((SessionStats) -> Void)?
    /// New connection established: the framebuffer to draw from (main).
    var onFramebuffer: ((Framebuffer) -> Void)?
    /// Notify the viewer only at complete framebuffer update boundaries.
    var onFrameUpdate: (() -> Void)?
    /// Framebuffer size changed (main).
    var onGeometryChange: (() -> Void)?
    /// Remote cursor shape changed (main). nil image = hide.
    var onCursor: ((RemoteCursor) -> Void)?

    /// Password used when it isn't stored in the Keychain ("Remember password" off).
    private var transientPassword: String?
    private let queue = DispatchQueue(label: "rd.vnc.connect", qos: .userInteractive)
    private var connector: Connector?
    private var client: RFBClient?
    private var connected = false
    private var useFullColorFallback = false
    private var connectionGen = 0
    private var retries = 0
    private let backoff: [TimeInterval] = [1, 2, 4]
    private var retryWork: DispatchWorkItem?
    private var handshakeTimeout: DispatchWorkItem?
    private var timer: Timer?
    private var active = false
    private var suspended = false
    private var pathKind = "–"
    private var lastBytes = 0
    private var lastUpdates = 0
    private var lastTick = Date()

    /// Pointer/key translation; sends to whichever client is current. Created on first connect
    /// and kept across reconnects so the pointer position survives.
    private var translator: VNCInputTranslator?

    init(host: SavedHost, password: String?) {
        self.host = host
        self.transientPassword = password
    }

    // MARK: RemoteSession geometry

    var contentSize: CGSize? {
        guard let s = serverInfo, s.width > 0, s.height > 0 else { return nil }
        return CGSize(width: s.width, height: s.height)
    }

    /// Relative pointer units are framebuffer pixels (that's what the translator uses).
    var pointerSpaceSize: CGSize { contentSize ?? CGSize(width: 1440, height: 900) }

    /// Current pointer position in framebuffer pixels.
    var cursorPixel: CGPoint? { translator.map { CGPoint(x: $0.x, y: $0.y) } }

    var cursorNormalized: CGPoint? {
        guard let t = translator, t.width > 0, t.height > 0 else { return nil }
        return CGPoint(x: t.x / Double(t.width), y: t.y / Double(t.height))
    }

    var supportsClipboard: Bool { true }

    // MARK: Lifecycle

    func start() {
        active = true
        suspended = false
        retries = 0
        connect(isRetry: false)
        startTimer()
    }

    func stop() {
        active = false
        retryWork?.cancel()
        timer?.invalidate()
        timer = nil
        teardown()
    }

    func retry() {
        guard active else { return }
        retries = 0
        retryWork?.cancel()
        connect(isRetry: false)
    }

    func suspend() {
        guard active else { return }
        suspended = true
        retryWork?.cancel()
        teardown()
    }

    func resume() {
        guard active, suspended else { return }
        suspended = false
        retries = 0
        connect(isRetry: false)
    }

    private func teardown() {
        connectionGen += 1
        connected = false
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        connector?.cancel()
        connector = nil
        // Callbacks of an old client are ignored via the generation check (not cleared here:
        // they are read on the client's queue).
        client?.close()
        client = nil
    }

    // MARK: Connect

    private func connect(isRetry: Bool) {
        teardown()
        let gen = connectionGen
        if !isRetry { state = .connecting }

        if let fresh = HostStore.shared.host(host.hostID) { host = fresh }
        guard let username = host.username, !username.isEmpty,
              let password = transientPassword ?? HostStore.shared.vncPassword(for: host.hostID) else {
            state = .needsLogin(nil)
            return
        }
        let endpoints = HostStore.shared.endpoints(for: host)

        let connector = Connector(queue: queue)
        self.connector = connector
        connector.connect(to: endpoints) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.connector = nil
                switch result {
                case .failure(let e): self.handleDrop(e)
                case .success(let nw): self.establish(nw, username: username, password: password, gen: gen)
                }
            }
        }
    }

    private func establish(_ nw: NWConnection, username: String, password: String, gen: Int) {
        let winner = nw.currentPath?.remoteEndpoint ?? nw.endpoint
        let viaBonjour = nw.endpoint.pathKind == "LAN (Bonjour)"

        let remote = winner.pathKind == "Tailscale" || nw.endpoint.pathKind == "Tailscale"
            || nw.currentPath?.usesInterfaceType(.cellular) == true
        let format = useFullColorFallback ? .fullColor : AppSettings.screenSharingColor.format(remote: remote)
        let client = RFBClient(connection: nw, pixelFormat: format, paceLargeUpdates: true)
        self.client = client
        // A partially drawn scroll shows rows from multiple scroll positions.
        client.onUpdate = { [weak self] in self?.onFrameUpdate?() }
        client.onResize = { [weak self] w, h in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.applySize(width: w, height: h)
            }
        }
        client.onCursor = { [weak self] cur in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.cursor = cur
                self.onCursor?(cur)
            }
        }

        // Set before login so a drop right after it can't be missed; failures during login
        // are handled by the login task instead.
        client.onClose = { [weak self] err in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen, self.connected else { return }
                // Some servers accept the login but disconnect on a 16-bit request.
                // Use the normal reconnect path, retaining full color for this session.
                if self.client?.pixelFormat == .rgb565, self.client?.updatesReceived == 0 {
                    self.useFullColorFallback = true
                }
                self.connected = false
                self.client = nil
                self.handleDrop(err ?? RDError.closed)
            }
        }

        // Apple's login (DH + bignum math) plus the first update can take a moment; give it a bound.
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.connectionGen == gen, !self.connected else { return }
            // Bumps the generation, so the pending login's failure is ignored (no double retry).
            self.teardown()
            self.handleDrop(RDError.timeout)
        }
        handshakeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let info = try await client.connect(username: username, password: password)
                DispatchQueue.main.async {
                    guard let self, self.connectionGen == gen else { client.close(); return }
                    self.didConnect(client, info: info, winner: winner, viaBonjour: viaBonjour, gen: gen)
                }
            } catch {
                client.close()
                DispatchQueue.main.async {
                    guard let self, self.connectionGen == gen else { return }
                    self.client = nil
                    self.handleDrop(error)
                }
            }
        }
    }

    private func didConnect(_ client: RFBClient, info: RFBClient.ServerInfo, winner: NWEndpoint, viaBonjour: Bool, gen: Int) {
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        connected = true
        retries = 0
        lastBytes = 0
        lastUpdates = 0
        pathKind = viaBonjour ? "LAN (Bonjour)" : winner.pathKind

        HostStore.shared.update(host.hostID) {
            if let addr = winner.rememberableHost { $0.lastGoodAddress = addr }
            $0.lastConnected = Date()
        }
        if let fresh = HostStore.shared.host(host.hostID) { host = fresh }

        serverInfo = info
        onFramebuffer?(client.framebuffer)
        applySize(width: info.width, height: info.height)
        // Put the Mac's pointer where our cursor overlay shows it (also clamps after a resize).
        translator?.handle(.pointerRelative(dx: 0, dy: 0))
        state = .streaming
    }

    private func applySize(width: Int, height: Int) {
        serverInfo?.width = width
        serverInfo?.height = height
        if let t = translator {
            t.width = width
            t.height = height
        } else {
            translator = VNCInputTranslator(width: width, height: height) { [weak self] data in
                self?.client?.sendInput(data)
            }
        }
        let color = client?.pixelFormat == .rgb565 ? "16-bit" : "24-bit"
        stats.resolution = "\(width)×\(height) · \(color)"
        onGeometryChange?()
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        guard let rd = error as? RDError else { return false }
        if rd == .authFailed { return true }
        if case .remote(let msg) = rd, msg.hasPrefix("Login failed") { return true }
        return false
    }

    private func handleDrop(_ error: Error) {
        guard active, !suspended else { return }
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        if Self.isAuthFailure(error) {
            // Never retry bad credentials (macOS may lock the account / throttle), and don't
            // reuse a rejected saved password next time.
            transientPassword = nil
            HostStore.shared.setVNCPassword(nil, for: host.hostID)
            state = .needsLogin("Wrong username or password")
            return
        }
        if case .remote(let msg) = error as? RDError {
            state = .failed(msg)
            return
        }
        if retries < backoff.count {
            let delay = backoff[retries]
            retries += 1
            state = .reconnecting(attempt: retries)
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.active, !self.suspended else { return }
                self.connect(isRetry: true)
            }
            retryWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            state = .failed(Self.message(for: error))
        }
    }

    static func message(for error: Error) -> String {
        if let rd = error as? RDError {
            switch rd {
            case .timeout: return "Timed out. Is the Mac awake, with Screen Sharing on?"
            case .remote(let msg): return msg
            case .closed: return "The Mac closed the connection."
            default: return rd.localizedDescription
            }
        }
        if let nw = error as? NWError {
            switch nw {
            case .posix(let code) where code == .ECONNREFUSED:
                return "Connection refused. Turn on Screen Sharing on the Mac (System Settings → General → Sharing)."
            case .dns:
                return "Can’t find the Mac. Check the address, or that Tailscale is on."
            default:
                return "Couldn't connect (\(nw.localizedDescription))"
            }
        }
        return error.localizedDescription
    }

    // MARK: Sending

    func send(_ event: InputEvent) {
        guard connected else { return }
        translator?.handle(event)
    }

    func click(_ button: MouseButton, at point: CGPoint?, modifiers: Modifiers) {
        guard connected else { return }
        translator?.click(button, at: point, modifiers: modifiers)
    }

    func sendClipboard(_ text: String) {
        client?.sendClipboard(text)
    }

    // MARK: Stats

    private func startTimer() {
        timer?.invalidate()
        lastTick = Date()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let now = Date()
        let dt = max(0.001, now.timeIntervalSince(lastTick))
        lastTick = now
        if let c = client, connected {
            let bytes = c.bytesReceived, updates = c.updatesReceived
            stats.mbps = Double(max(0, bytes - lastBytes)) * 8 / dt / 1_000_000
            stats.fps = Double(max(0, updates - lastUpdates)) / dt
            stats.inputWriteMS = c.lastInputWriteMS
            stats.inputUpdateMS = c.lastInputUpdateMS
            stats.lastTransferMS = updates > lastUpdates ? c.lastTransferMS : nil
            lastBytes = bytes
            lastUpdates = updates
        } else {
            stats.inputWriteMS = nil
            stats.inputUpdateMS = nil
            stats.lastTransferMS = nil
            stats.mbps = 0
            stats.fps = 0
        }
        stats.path = state == .streaming ? pathKind : "–"
        onStats?(stats)
    }
}
