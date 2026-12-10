import Foundation
import Network
import RDKit

/// One-shot pairing: connect in `.pair` mode with the 6-digit code, receive the host secret, save, close.
final class PairingController: ObservableObject {
    enum State: Equatable {
        case idle
        case pairing
        case failed(String)
        case paired(SavedHost)
    }

    @Published private(set) var state: State = .idle

    private let queue = DispatchQueue(label: "rd.pairing")
    private var connector: Connector?
    private var connection: RDConnection?
    private var attempt = 0
    private var resultTimer: DispatchWorkItem?

    /// - Parameters:
    ///   - customName: overrides the host-reported name (manual add).
    ///   - manualAddress: user-entered address to remember with the host.
    func pair(endpoint: NWEndpoint, code: String, customName: String? = nil, manualAddress: HostAddress? = nil) {
        cancel()
        attempt += 1
        let myAttempt = attempt
        state = .pairing

        let connector = Connector(queue: queue)
        self.connector = connector
        connector.connect(to: [endpoint]) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.attempt == myAttempt else { return }
                switch result {
                case .failure(let e):
                    self.fail(myAttempt, e)
                case .success(let nw):
                    self.start(nw, code: code, customName: customName, manualAddress: manualAddress, attempt: myAttempt)
                }
            }
        }
    }

    private func start(_ nw: NWConnection, code: String, customName: String?, manualAddress: HostAddress?, attempt myAttempt: Int) {
        let conn = RDConnection(connection: nw,
                                role: .client(mode: .pair, authSecret: PairingSecret.fromCode(code),
                                              name: HostStore.deviceName, deviceID: HostStore.deviceID),
                                queue: queue)
        connection = conn
        conn.onEstablished = { [weak self, weak conn] _ in
            conn?.send(.clientInfo(HostStore.clientInfo))
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.attempt == myAttempt, self.state == .pairing else { return }
                self.fail(myAttempt, RDError.timeout)
            }
            DispatchQueue.main.async {
                self?.resultTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timer)
            }
        }
        conn.onControl = { [weak self, weak conn] msg in
            switch msg {
            case .pairResult(let r):
                let winner = nw.currentPath?.remoteEndpoint ?? nw.endpoint
                conn?.close()
                DispatchQueue.main.async {
                    guard let self, self.attempt == myAttempt else { return }
                    self.save(r, customName: customName, manualAddress: manualAddress, winner: winner)
                }
            case .error(let e):
                DispatchQueue.main.async { self?.fail(myAttempt, RDError.remote(e)) }
            default:
                break
            }
        }
        conn.onClose = { [weak self] err in
            DispatchQueue.main.async {
                guard let self, self.attempt == myAttempt, self.state == .pairing else { return }
                self.fail(myAttempt, err ?? RDError.closed)
            }
        }
        conn.start()
    }

    private func save(_ r: PairResult, customName: String?, manualAddress: HostAddress?, winner: NWEndpoint) {
        resultTimer?.cancel()
        Keychain.save(r.secret, account: r.hostID)
        let store = HostStore.shared
        var addresses = r.addresses
        if let manualAddress, !addresses.contains(where: { $0.host == manualAddress.host }) {
            addresses.append(manualAddress)
        }
        if let old = store.host(r.hostID) {
            addresses = HostStore.merge(addresses, into: old.addresses)
        }
        let name = (customName?.isEmpty == false) ? customName! : r.hostName
        let host = SavedHost(hostID: r.hostID, name: name, port: r.port, addresses: addresses,
                             lastGoodAddress: winner.rememberableHost ?? store.host(r.hostID)?.lastGoodAddress,
                             lastConnected: store.host(r.hostID)?.lastConnected)
        store.upsert(host)
        connection = nil
        connector = nil
        state = .paired(host)
    }

    private func fail(_ myAttempt: Int, _ error: Error) {
        guard attempt == myAttempt else { return }
        resultTimer?.cancel()
        connection?.close()
        connection = nil
        connector = nil
        state = .failed(Self.message(for: error))
    }

    static func message(for error: Error) -> String {
        if let rd = error as? RDError {
            switch rd {
            case .authFailed: return "Wrong code"
            case .remote(let msg): return msg
            case .timeout: return "Timed out. Is the pairing window open on the Mac?"
            default: return rd.localizedDescription
            }
        }
        if let nw = error as? NWError {
            switch nw {
            case .posix(let code) where code == .ECONNREFUSED: return "Connection refused. Is the host app running?"
            default: return "Couldn't connect (\(nw.localizedDescription))"
            }
        }
        return error.localizedDescription
    }

    func cancel() {
        attempt += 1
        resultTimer?.cancel()
        connector?.cancel()
        connection?.close()
        connector = nil
        connection = nil
        if state == .pairing { state = .idle }
    }

    func reset() {
        cancel()
        state = .idle
    }
}
