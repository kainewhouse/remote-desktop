import Foundation
import Network
import UIKit
import RDKit

struct SavedHost: Codable, Identifiable, Hashable {
    var hostID: String
    var name: String
    var port: UInt16
    var addresses: [HostAddress]
    var lastGoodAddress: String?
    var lastConnected: Date?

    var id: String { hostID }
}

/// Saved hosts (UserDefaults JSON + Keychain secrets) merged with Bonjour discovery.
final class HostStore: ObservableObject {
    static let shared = HostStore()

    @Published private(set) var saved: [SavedHost] = []
    @Published private(set) var discovered: [DiscoveredHost] = []

    private let browser = HostBrowser()
    private let defaultsKey = "savedHosts.v1"
    private var browsing = false

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let hosts = try? JSONDecoder().decode([SavedHost].self, from: data) {
            saved = hosts
        }
        browser.onChange = { [weak self] hosts in
            DispatchQueue.main.async {
                self?.discovered = hosts.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
    }

    // MARK: Device identity

    static var deviceID: String {
        let key = "deviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    static var deviceName: String { UIDevice.current.name }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var clientInfo: ClientInfo {
        ClientInfo(deviceID: deviceID, deviceName: deviceName, appVersion: appVersion)
    }

    // MARK: Browsing

    func startBrowsing() {
        guard !browsing else { return }
        browsing = true
        browser.start()
    }

    func stopBrowsing() {
        guard browsing else { return }
        browsing = false
        browser.stop()
        discovered = []
    }

    // MARK: Saved hosts

    func host(_ hostID: String) -> SavedHost? { saved.first { $0.hostID == hostID } }

    func isPaired(_ hostID: String?) -> Bool {
        guard let hostID else { return false }
        return host(hostID) != nil
    }

    func discoveredEndpoint(for hostID: String) -> NWEndpoint? {
        discovered.first { $0.hostID == hostID }?.endpoint
    }

    func secret(for hostID: String) -> Data? { Keychain.load(account: hostID) }

    func upsert(_ host: SavedHost) {
        if let i = saved.firstIndex(where: { $0.hostID == host.hostID }) {
            saved[i] = host
        } else {
            saved.append(host)
        }
        persist()
    }

    func update(_ hostID: String, _ mutate: (inout SavedHost) -> Void) {
        guard let i = saved.firstIndex(where: { $0.hostID == hostID }) else { return }
        mutate(&saved[i])
        persist()
    }

    func delete(_ hostID: String) {
        saved.removeAll { $0.hostID == hostID }
        Keychain.delete(account: hostID)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    /// Bonjour first, then the last address that worked, then LAN, Tailscale, hostnames.
    func endpoints(for host: SavedHost) -> [NWEndpoint] {
        var eps: [NWEndpoint] = []
        if let bonjour = discoveredEndpoint(for: host.hostID) { eps.append(bonjour) }
        var hosts: [String] = []
        if let last = host.lastGoodAddress, !last.isEmpty { hosts.append(last) }
        let order: [HostAddress.Kind] = [.lan, .tailscale, .hostname]
        for kind in order {
            for a in host.addresses where a.kind == kind && !hosts.contains(a.host) {
                hosts.append(a.host)
            }
        }
        eps += hosts.map { NWEndpoint.host($0, port: host.port) }
        return eps
    }

    /// Classifies a user-entered address.
    static func address(for text: String) -> HostAddress {
        let parts = text.split(separator: ".")
        let isIPv4 = parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
        if isIPv4 { return HostAddress(host: text, kind: NetworkInterfaces.isTailscale(text) ? .tailscale : .lan) }
        return HostAddress(host: text, kind: .hostname)
    }

    /// Merge fresh host-reported addresses with user-entered hostnames we already know.
    static func merge(_ fresh: [HostAddress], into old: [HostAddress]) -> [HostAddress] {
        var out = fresh
        for a in old where !out.contains(where: { $0.host == a.host }) && a.kind == .hostname {
            out.append(a)
        }
        return out
    }
}

extension NWEndpoint {
    /// Address string worth remembering (IPv4 or DNS name); nil for Bonjour/IPv6 link-local.
    var rememberableHost: String? {
        guard case .hostPort(let host, _) = self else { return nil }
        switch host {
        case .ipv4(let a):
            return "\(a)".components(separatedBy: "%").first
        case .name(let n, _):
            return n
        case .ipv6(let a):
            let s = "\(a)"
            return s.lowercased().hasPrefix("fe80") ? nil : s
        @unknown default:
            return nil
        }
    }

    /// "LAN" / "Tailscale" description for stats.
    var pathKind: String {
        switch self {
        case .service: return "LAN (Bonjour)"
        case .hostPort(let host, _):
            if case .ipv4(let a) = host {
                let s = "\(a)".components(separatedBy: "%").first ?? ""
                return NetworkInterfaces.isTailscale(s) ? "Tailscale" : "LAN"
            }
            if case .name(let n, _) = host, n.hasSuffix(".ts.net") { return "Tailscale" }
            return "Remote"
        default:
            return "?"
        }
    }
}
