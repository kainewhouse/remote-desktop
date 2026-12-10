import Foundation
import Network

public struct DiscoveredHost: Hashable, Sendable {
    public var name: String
    public var hostID: String?
    public var endpoint: NWEndpoint
}

/// Bonjour browser for `_rdesktop._tcp` (LAN only — mDNS doesn't cross Tailscale).
public final class HostBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "rd.browser")
    public var onChange: (([DiscoveredHost]) -> Void)?

    public let serviceType: String

    /// `type`: RDConstants.bonjourType (fast-mode host app) or RDConstants.screenSharingBonjourType (built-in Screen Sharing).
    public init(type: String = RDConstants.bonjourType) { serviceType = type }

    public func start() {
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let hosts = results.compactMap { r -> DiscoveredHost? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                var hostID: String?
                if case .bonjour(let txt) = r.metadata { hostID = txt["id"] }
                return DiscoveredHost(name: name, hostID: hostID, endpoint: r.endpoint)
            }
            self?.onChange?(hosts)
        }
        b.stateUpdateHandler = { st in
            if case .failed = st { b.cancel() }
        }
        b.start(queue: queue)
        browser = b
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }
}

public enum NetworkInterfaces {
    /// Non-loopback IPv4 addresses; 100.64.0.0/10 tagged as Tailscale.
    public static func ipv4Addresses() -> [HostAddress] {
        var result: [HostAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            result.append(HostAddress(host: ip, kind: isTailscale(ip) ? .tailscale : .lan))
        }
        // Dedup, LAN first.
        var seen = Set<String>()
        return result.filter { seen.insert($0.host).inserted }.sorted { $0.kind == .lan && $1.kind != .lan }
    }

    public static func isTailscale(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (64...127).contains(parts[1])
    }
}
