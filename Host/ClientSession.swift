import Foundation
import AppKit
import Network
import ApplicationServices
import RDKit

/// One client connection: handshake mode, control-message handling, its stream and input.
/// All state is confined to the connection's queue.
final class ClientSession: @unchecked Sendable {
    let id = UUID()
    let rd: RDConnection
    private let queue: DispatchQueue
    private unowned let server: HostServer

    private(set) var mode: HandshakeMode?
    private(set) var deviceName = "Unknown device"
    private(set) var deviceID = ""
    private var streamer: ScreenStreamer?
    private var generation: UInt32 = 0
    private let injector = InputInjector()
    private var warnedAccessibility = false

    init(connection: NWConnection, server: HostServer) {
        self.server = server
        queue = DispatchQueue(label: "rd.client", qos: .userInitiated)
        let identity = server.identity
        let pairing = server.pairing
        rd = RDConnection(connection: connection, role: .host(name: server.hostName, hostID: identity.hostID, secretFor: { hello in
            switch hello.mode ?? .session {
            case .session:
                return .success(identity.secret)
            case .pair:
                if let secret = pairing.currentSecret() { return .success(secret) }
                Log.pairing.warning("Pair attempt from \(hello.name, privacy: .public) while pairing closed")
                return .failure(.remote("Pairing is not open on the Mac. Click 'Pair new device' in the menu bar."))
            }
        }), queue: queue)
    }

    var summary: ConnectedClient {
        ConnectedClient(id: id, name: deviceName, address: rd.remoteDescription, streaming: streamer != nil)
    }

    func start() {
        rd.onAuthFailed = { [weak self] hello in
            guard let self else { return }
            if hello.mode == .pair {
                Log.pairing.warning("Wrong pairing code from \(hello.name, privacy: .public) at \(self.rd.remoteDescription, privacy: .public)")
                self.server.pairing.recordFailure()
            } else {
                Log.server.warning("Session auth failed for \(hello.name, privacy: .public) at \(self.rd.remoteDescription, privacy: .public) (stale secret?)")
            }
        }
        rd.onEstablished = { [weak self] hello in self?.established(hello) }
        rd.onControl = { [weak self] msg in self?.handle(msg) }
        rd.onClose = { [weak self] error in self?.closed(error) }
        rd.start()
    }

    func close() { rd.close() }

    // MARK: Events (connection queue)

    private func established(_ hello: HelloMessage) {
        mode = hello.mode ?? .session
        deviceName = hello.name.isEmpty ? "Unknown device" : hello.name
        deviceID = hello.id
        Log.server.notice("Client \(self.deviceName, privacy: .public) established (\(self.mode?.rawValue ?? "?", privacy: .public)) from \(self.rd.remoteDescription, privacy: .public)")

        switch mode {
        case .pair:
            let identity = server.identity
            rd.send(.pairResult(PairResult(hostID: identity.hostID, hostName: server.hostName, secret: identity.secret,
                                           port: RDConstants.defaultPort, addresses: HostNames.addresses())))
            server.pairing.recordSuccess(deviceName: deviceName)
            identity.addDevice(id: deviceID, name: deviceName)
            // Give the client time to read the result; it normally disconnects itself.
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.rd.close() }
        default:
            KeepAwake.shared.declareUserActivity()
            rd.send(.hostInfo(server.makeHostInfo()))
            server.clientChanged(summary)
        }
    }

    private func handle(_ msg: ControlMessage) {
        // A pairing connection may only ping; everything else needs a session.
        if mode != .session {
            if case .ping(let v) = msg { rd.send(.pong(v)) }
            return
        }
        switch msg {
        case .clientInfo(let info):
            if !info.deviceName.isEmpty { deviceName = info.deviceName }
            server.clientChanged(summary)
        case .startStream(let config):
            startStream(config)
        case .stopStream:
            stopStream()
        case .requestKeyframe:
            streamer?.requestKeyframe()
        case .input(let event):
            handleInput(event)
        case .ping(let v):
            rd.send(.pong(v))
        case .clipboard(let text):
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        case .hostInfo, .pairResult, .streamStarted, .pong, .error:
            break // host -> client only
        }
    }

    private func startStream(_ config: StreamConfig) {
        stopStream(notify: false)
        generation &+= 1
        let s = ScreenStreamer(connection: rd, config: config, generation: generation)
        streamer = s
        injector.displayID = s.displayID
        KeepAwake.shared.declareUserActivity()
        s.onError = { [weak self, weak s] message in
            guard let self else { return }
            self.queue.async {
                guard let s, self.streamer === s else { return }
                self.rd.send(.error(message))
                self.stopStream()
            }
        }
        s.start(ready: { [weak self] info in
            self?.rd.send(.streamStarted(info))
        }, failed: { [weak self, weak s] message in
            guard let self else { return }
            self.rd.send(.error(message))
            self.queue.async {
                guard let s, self.streamer === s else { return }
                self.stopStream()
            }
        })
        server.clientChanged(summary)
    }

    private func stopStream(notify: Bool = true) {
        guard let s = streamer else { return }
        streamer = nil
        s.stop()
        if notify { server.clientChanged(summary) }
    }

    private func handleInput(_ event: InputEvent) {
        guard AXIsProcessTrusted() else {
            if !warnedAccessibility {
                warnedAccessibility = true
                Log.input.warning("Dropping input: Accessibility permission not granted")
                rd.send(.error("Accessibility permission not granted on the Mac"))
            }
            return
        }
        warnedAccessibility = false
        KeepAwake.shared.declareUserActivity()
        injector.handle(event)
    }

    private func closed(_ error: Error?) {
        stopStream(notify: false)
        injector.releaseAll()
        if let error {
            Log.server.notice("Client \(self.deviceName, privacy: .public) disconnected: \(error.localizedDescription, privacy: .public)")
        } else {
            Log.server.notice("Client \(self.deviceName, privacy: .public) disconnected")
        }
        server.remove(self)
    }
}
