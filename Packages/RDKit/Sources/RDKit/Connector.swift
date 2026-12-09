import Foundation
import Network

/// Races TCP connections to several endpoints; the first to become ready wins.
public final class Connector: @unchecked Sendable {
    private let queue: DispatchQueue
    private var candidates: [NWConnection] = []
    private var finished = false
    private var failures = 0
    private var completion: ((Result<NWConnection, Error>) -> Void)?
    private var lastError: Error?

    public init(queue: DispatchQueue) { self.queue = queue }

    /// `endpoints` are tried in parallel, with a small stagger to prefer earlier ones.
    public func connect(to endpoints: [NWEndpoint], timeout: TimeInterval = 8, completion: @escaping (Result<NWConnection, Error>) -> Void) {
        queue.async { [self] in
            self.completion = completion
            guard !endpoints.isEmpty else { return finish(.failure(RDError.malformed("no addresses for host"))) }
            for (i, ep) in endpoints.enumerated() {
                let conn = NWConnection(to: ep, using: RDConnection.tcpParameters())
                candidates.append(conn)
                conn.stateUpdateHandler = { [weak self, weak conn] st in
                    guard let self, let conn else { return }
                    switch st {
                    case .ready:
                        self.finish(.success(conn))
                    case .failed(let e), .waiting(let e):
                        self.lastError = e
                        conn.cancel()
                        self.failures += 1
                        if self.failures >= self.candidates.count && self.candidates.count == endpoints.count {
                            self.finish(.failure(e))
                        }
                    default: break
                    }
                }
                queue.asyncAfter(deadline: .now() + 0.15 * Double(i)) { [weak self] in
                    guard let self, !self.finished else { return }
                    conn.start(queue: self.queue)
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(.failure(self?.lastError ?? RDError.timeout))
            }
        }
    }

    public func cancel() {
        queue.async { [self] in finish(.failure(RDError.closed)) }
    }

    private func finish(_ result: Result<NWConnection, Error>) {
        guard !finished else { return }
        finished = true
        var winner: NWConnection?
        if case .success(let c) = result { winner = c }
        for c in candidates where c !== winner {
            c.stateUpdateHandler = nil
            c.cancel()
        }
        winner?.stateUpdateHandler = nil
        let cb = completion
        completion = nil
        cb?(result)
    }
}

public extension NWEndpoint {
    static func host(_ host: String, port: UInt16) -> NWEndpoint {
        .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 47800)
    }
}
