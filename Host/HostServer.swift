import Foundation
import Network
import ApplicationServices
import CoreGraphics
import RDKit

struct ConnectedClient: Identifiable, Hashable {
    var id: UUID
    var name: String
    var address: String
    var streaming: Bool
}

enum ListenerStatus: Equatable {
    case starting
    case listening
    case failed(String)
}

/// TCP listener on port 47800 with Bonjour advertisement; owns the client sessions.
final class HostServer: @unchecked Sendable {
    let identity: IdentityStore
    let pairing: PairingManager
    let hostName: String

    /// Main-thread callbacks for the UI.
    var onStatus: ((ListenerStatus) -> Void)?
    var onClients: (([ConnectedClient]) -> Void)?

    private let queue = DispatchQueue(label: "rd.server")
    private var listener: NWListener?
    private let lock = NSLock()
    private var sessions: [UUID: ClientSession] = [:]
    private var summaries: [UUID: ConnectedClient] = [:]
    private var order: [UUID] = []

    init(identity: IdentityStore, pairing: PairingManager) {
        self.identity = identity
        self.pairing = pairing
        self.hostName = HostNames.computerName
    }

    func start() {
        queue.async { [self] in startListener() }
    }

    private func startListener() {
        listener?.cancel()
        listener = nil
        report(.starting)
        let l: NWListener
        do {
            l = try NWListener(using: RDConnection.tcpParameters(), on: NWEndpoint.Port(rawValue: RDConstants.defaultPort)!)
        } catch {
            Log.server.error("NWListener creation failed: \(error.localizedDescription, privacy: .public)")
            report(.failed("Can't listen on port \(RDConstants.defaultPort): \(error.localizedDescription)"))
            scheduleRestart()
            return
        }
        l.service = NWListener.Service(name: hostName, type: RDConstants.bonjourType,
                                       txtRecord: NWTXTRecord(["id": identity.hostID]))
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.listener === l else { return }
            switch state {
            case .ready:
                Log.server.notice("Listening on port \(RDConstants.defaultPort)")
                self.report(.listening)
            case .failed(let error):
                Log.server.error("Listener failed: \(error.localizedDescription, privacy: .public)")
                self.report(.failed("Listener failed: \(error.localizedDescription)"))
                l.cancel()
                self.listener = nil
                self.scheduleRestart()
            case .waiting(let error):
                Log.server.warning("Listener waiting: \(error.localizedDescription, privacy: .public)")
                self.report(.failed("Waiting: \(error.localizedDescription)"))
            default:
                break
            }
        }
        l.serviceRegistrationUpdateHandler = { change in
            switch change {
            case .add(let ep): Log.server.info("Bonjour registered: \(String(describing: ep), privacy: .public)")
            case .remove(let ep): Log.server.info("Bonjour removed: \(String(describing: ep), privacy: .public)")
            @unknown default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener = l
        l.start(queue: queue)
    }

    private func scheduleRestart() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.listener == nil else { return }
            self.startListener()
        }
    }

    private func accept(_ conn: NWConnection) {
        Log.server.info("Incoming connection from \(String(describing: conn.endpoint), privacy: .public)")
        let session = ClientSession(connection: conn, server: self)
        lock.withLock { sessions[session.id] = session }
        session.start()
    }

    // MARK: Session bookkeeping (any queue)

    func clientChanged(_ summary: ConnectedClient) {
        lock.withLock {
            guard sessions[summary.id] != nil else { return }
            if summaries[summary.id] == nil { order.append(summary.id) }
            summaries[summary.id] = summary
        }
        publishClients()
    }

    func remove(_ session: ClientSession) {
        lock.withLock {
            sessions[session.id] = nil
            summaries[session.id] = nil
            order.removeAll { $0 == session.id }
        }
        publishClients()
    }

    /// Disconnects every client (e.g. after "Forget all devices").
    func disconnectAll() {
        let all = lock.withLock { Array(sessions.values) }
        all.forEach { $0.close() }
    }

    private func publishClients() {
        let list = lock.withLock { order.compactMap { summaries[$0] } }
        DispatchQueue.main.async { [weak self] in self?.onClients?(list) }
    }

    private func report(_ status: ListenerStatus) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }

    func makeHostInfo() -> HostInfo {
        HostInfo(hostID: identity.hostID, hostName: hostName, port: RDConstants.defaultPort,
                 addresses: HostNames.addresses(), displays: Displays.all(),
                 screenRecordingGranted: CGPreflightScreenCaptureAccess(),
                 accessibilityGranted: AXIsProcessTrusted())
    }
}
