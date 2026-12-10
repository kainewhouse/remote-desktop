import Foundation
import Network
import CoreGraphics
import RDKit

/// One live session with a saved host: connect (racing endpoints), handshake, stream, ping, reconnect.
/// Public API and callbacks are main-thread only, except `onVideo`, which is called on the connection queue.
final class SessionController: RemoteSession {
    typealias State = SessionState
    typealias Stats = SessionStats

    private(set) var host: SavedHost
    private(set) var state: State = .connecting { didSet { if state != oldValue { onStateChange?(state) } } }
    private(set) var hostInfo: HostInfo?
    private(set) var streamInfo: StreamInfo?
    private(set) var stats = Stats()
    private(set) var config: StreamConfig

    var onStateChange: ((State) -> Void)?
    var onHostInfo: ((HostInfo) -> Void)?
    var onStreamStarted: ((StreamInfo) -> Void)?
    var onBanner: ((String) -> Void)?
    var onStats: ((Stats) -> Void)?
    /// Called on the connection queue for every received frame.
    var onVideo: ((VideoFrame) -> Void)?
    /// Called (main) whenever a fresh connection is established, so the video pipeline can reset.
    var onNewConnection: (() -> Void)?

    private let queue = DispatchQueue(label: "rd.session", qos: .userInteractive)
    private var connector: Connector?
    private var connection: RDConnection?
    private var connectionGen = 0
    private var retries = 0
    private let backoff: [TimeInterval] = [1, 2, 4]
    private var retryWork: DispatchWorkItem?
    private var timer: Timer?
    private var active = false
    private var suspended = false
    private var pathKind = "–"

    // Counters touched on the connection queue.
    private let counterLock = NSLock()
    private var frameCount = 0
    private var byteCount = 0
    private var lastTick = Date()

    init(host: SavedHost, quality: QualityPreset) {
        self.host = host
        self.config = quality.config
    }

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

    /// Manual retry after failure.
    func retry() {
        guard active else { return }
        retries = 0
        retryWork?.cancel()
        connect(isRetry: false)
    }

    /// App went to background: iOS will kill the socket anyway, so close it cleanly.
    func suspend() {
        guard active else { return }
        suspended = true
        retryWork?.cancel()
        teardown()
    }

    /// App returned to foreground.
    func resume() {
        guard active, suspended else { return }
        suspended = false
        retries = 0
        connect(isRetry: false)
    }

    private func teardown() {
        connectionGen += 1
        connector?.cancel()
        connector = nil
        connection?.close()
        connection = nil
    }

    // MARK: Connect

    private func connect(isRetry: Bool) {
        teardown()
        let gen = connectionGen
        if !isRetry { state = .connecting }

        guard let secret = HostStore.shared.secret(for: host.hostID) else {
            state = .failed("No saved key for this Mac. Remove it and pair again.")
            return
        }
        if let fresh = HostStore.shared.host(host.hostID) { host = fresh }
        let endpoints = HostStore.shared.endpoints(for: host)

        let connector = Connector(queue: queue)
        self.connector = connector
        connector.connect(to: endpoints) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.connector = nil
                switch result {
                case .failure(let e): self.handleDrop(e)
                case .success(let nw): self.establish(nw, secret: secret, gen: gen)
                }
            }
        }
    }

    private func establish(_ nw: NWConnection, secret: Data, gen: Int) {
        let conn = RDConnection(connection: nw,
                                role: .client(mode: .session, authSecret: secret,
                                              name: HostStore.deviceName, deviceID: HostStore.deviceID),
                                queue: queue)
        connection = conn

        conn.onEstablished = { [weak self, weak conn] _ in
            conn?.send(.clientInfo(HostStore.clientInfo))
            let winner = nw.currentPath?.remoteEndpoint ?? nw.endpoint
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.pathKind = nw.endpoint.pathKind == "LAN (Bonjour)" ? "LAN (Bonjour)" : winner.pathKind
                if let addr = winner.rememberableHost {
                    HostStore.shared.update(self.host.hostID) { $0.lastGoodAddress = addr }
                }
                self.onNewConnection?()
            }
        }
        conn.onControl = { [weak self] msg in
            if case .pong(let t) = msg {
                let now = DispatchTime.now().uptimeNanoseconds
                let rtt = now >= t ? Double(now - t) / 1e6 : nil
                DispatchQueue.main.async { self?.stats.rttMs = rtt }
                return
            }
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.handle(msg)
            }
        }
        conn.onVideo = { [weak self] frame in
            guard let self else { return }
            self.counterLock.lock()
            self.frameCount += 1
            self.byteCount += frame.data.count
            self.counterLock.unlock()
            self.onVideo?(frame)
        }
        conn.onClose = { [weak self] err in
            DispatchQueue.main.async {
                guard let self, self.connectionGen == gen else { return }
                self.connection = nil
                self.handleDrop(err ?? RDError.closed)
            }
        }
        conn.start()
    }

    private func handle(_ msg: ControlMessage) {
        switch msg {
        case .hostInfo(let info):
            hostInfo = info
            HostStore.shared.update(host.hostID) {
                $0.addresses = HostStore.merge(info.addresses, into: $0.addresses)
                $0.port = info.port
                $0.lastConnected = Date()
            }
            if let fresh = HostStore.shared.host(host.hostID) { host = fresh }
            if !info.screenRecordingGranted {
                onBanner?("Screen Recording isn't allowed on the Mac")
            } else if !info.accessibilityGranted {
                onBanner?("Accessibility isn't allowed on the Mac — input won't work")
            }
            // Keep the chosen display if it still exists.
            if let id = config.displayID, !info.displays.contains(where: { $0.id == id }) {
                config.displayID = nil
            }
            onHostInfo?(info)
            connection?.send(.startStream(config))
        case .streamStarted(let info):
            streamInfo = info
            retries = 0
            stats.resolution = "\(info.encodedWidth)×\(info.encodedHeight)"
            state = .streaming
            onStreamStarted?(info)
        case .error(let e):
            onBanner?(e)
        case .clipboard, .pairResult, .pong, .clientInfo, .startStream, .stopStream, .requestKeyframe, .input, .ping:
            break
        }
    }

    private func handleDrop(_ error: Error) {
        guard active, !suspended else { return }
        stats.rttMs = nil
        if let rd = error as? RDError, rd == .authFailed {
            state = .failed("This Mac no longer recognizes this phone. Remove it and pair again.")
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
            state = .failed(PairingController.message(for: error))
        }
    }

    // MARK: Sending

    func send(_ event: InputEvent) {
        connection?.send(.input(event))
    }

    func requestKeyframe() {
        connection?.send(.requestKeyframe)
    }

    func selectDisplay(_ id: UInt32) {
        config.displayID = id
        connection?.send(.startStream(config))
    }

    func setQuality(_ preset: QualityPreset) {
        let display = config.displayID
        config = preset.config
        config.displayID = display
        connection?.send(.startStream(config))
    }

    // MARK: Stats / ping

    private func startTimer() {
        timer?.invalidate()
        lastTick = Date()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        connection?.send(.ping(DispatchTime.now().uptimeNanoseconds))
        let now = Date()
        let dt = max(0.001, now.timeIntervalSince(lastTick))
        lastTick = now
        counterLock.lock()
        let frames = frameCount, bytes = byteCount
        frameCount = 0; byteCount = 0
        counterLock.unlock()
        stats.fps = Double(frames) / dt
        stats.mbps = Double(bytes) * 8 / dt / 1_000_000
        stats.path = state == .streaming ? pathKind : "–"
        onStats?(stats)
    }
}

// MARK: - RemoteSession

extension SessionController {
    var contentSize: CGSize? {
        guard let s = streamInfo else { return nil }
        if s.encodedWidth > 0, s.encodedHeight > 0 { return CGSize(width: s.encodedWidth, height: s.encodedHeight) }
        return CGSize(width: s.display.pointWidth, height: s.display.pointHeight)
    }

    var pointerSpaceSize: CGSize {
        if let d = streamInfo?.display, d.pointWidth > 0, d.pointHeight > 0 {
            return CGSize(width: d.pointWidth, height: d.pointHeight)
        }
        return CGSize(width: 1440, height: 900)
    }

    var supportsDisplayPicker: Bool { true }
    var supportsQuality: Bool { true }
    var displays: [DisplayInfo] { hostInfo?.displays ?? [] }
    var currentDisplayID: UInt32? { streamInfo?.display.id }
}
