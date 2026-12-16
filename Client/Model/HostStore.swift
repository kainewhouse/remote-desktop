import Foundation
import Network
import UIKit
import RDKit

enum HostKind: String, Codable, Hashable {
    /// macOS built-in Screen Sharing (VNC/RFB, Mac username + password). No app on the Mac.
    case screenSharing
    /// Custom H.264 host app (paired with a 6-digit code).
    case fastMode
}

struct SavedHost: Codable, Identifiable, Hashable {
    var hostID: String
    var name: String
    var port: UInt16
    var addresses: [HostAddress]
    var lastGoodAddress: String?
    var lastConnected: Date?
    var kind: HostKind = .fastMode
    /// Mac account name (Screen Sharing only).
    var username: String?
    /// Bonjour service name (`_rfb._tcp`) this host was discovered as (Screen Sharing only).
    var serviceName: String?

    var id: String { hostID }

    private enum CodingKeys: String, CodingKey {
        case hostID, name, port, addresses, lastGoodAddress, lastConnected, kind, username, serviceName
    }
}

extension SavedHost {
    /// Backward-compatible: data saved before Screen Sharing support has no `kind` (→ fast mode).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try c.decode(String.self, forKey: .hostID)
        name = try c.decode(String.self, forKey: .name)
        port = try c.decode(UInt16.self, forKey: .port)
        addresses = try c.decodeIfPresent([HostAddress].self, forKey: .addresses) ?? []
        lastGoodAddress = try c.decodeIfPresent(String.self, forKey: .lastGoodAddress)
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        kind = (try? c.decodeIfPresent(HostKind.self, forKey: .kind)) ?? .fastMode
        username = try c.decodeIfPresent(String.self, forKey: .username)
        serviceName = try c.decodeIfPresent(String.self, forKey: .serviceName)
    }

    var isScreenSharing: Bool { kind == .screenSharing }
}

/// Saved hosts (UserDefaults JSON + Keychain secrets) merged with Bonjour discovery.
final class HostStore: ObservableObject {
    static let shared = HostStore()

    @Published private(set) var saved: [SavedHost] = []
    /// Fast-mode host apps (`_rdesktop._tcp`).
    @Published private(set) var discovered: [DiscoveredHost] = []
    /// Macs with Screen Sharing turned on (`_rfb._tcp`).
    @Published private(set) var discoveredScreenSharing: [DiscoveredHost] = []

    private let browser = HostBrowser(type: RDConstants.bonjourType)
    private let screenSharingBrowser = HostBrowser(type: RDConstants.screenSharingBonjourType)
    private let defaultsKey = "savedHosts.v1"
    private let lastUsernameKey = "vnc.lastUsername"
    private var browsing = false

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let hosts = try? JSONDecoder().decode([SavedHost].self, from: data) {
            saved = hosts
        }
        browser.onChange = { [weak self] hosts in
            DispatchQueue.main.async {
                self?.discovered = Self.sorted(hosts)
            }
        }
        screenSharingBrowser.onChange = { [weak self] hosts in
            DispatchQueue.main.async {
                self?.discoveredScreenSharing = Self.sorted(hosts)
            }
        }
    }

    private static func sorted(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        hosts.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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
        screenSharingBrowser.start()
        browser.start()
    }

    func stopBrowsing() {
        guard browsing else { return }
        browsing = false
        screenSharingBrowser.stop()
        browser.stop()
        discovered = []
        discoveredScreenSharing = []
    }

    // MARK: Saved hosts

    func host(_ hostID: String) -> SavedHost? { saved.first { $0.hostID == hostID } }

    func isPaired(_ hostID: String?) -> Bool {
        guard let hostID else { return false }
        return host(hostID) != nil
    }

    func discoveredEndpoint(for hostID: String) -> NWEndpoint? {
        if let h = host(hostID), h.isScreenSharing {
            return discoveredScreenSharing(for: h)?.endpoint
        }
        return discovered.first { $0.hostID == hostID }?.endpoint
    }

    func secret(for hostID: String) -> Data? { Keychain.load(account: hostID) }

    // MARK: Screen Sharing hosts

    /// The discovered `_rfb._tcp` service for a saved Screen Sharing host (matched by sanitized service name).
    func discoveredScreenSharing(for host: SavedHost) -> DiscoveredHost? {
        let key = Self.sanitizedName(host.serviceName ?? host.name).lowercased()
        guard !key.isEmpty else { return nil }
        return discoveredScreenSharing.first { Self.sanitizedName($0.name).lowercased() == key }
    }

    /// The saved Screen Sharing host for a discovered `_rfb._tcp` service, if any.
    func savedScreenSharing(for d: DiscoveredHost) -> SavedHost? {
        let key = Self.sanitizedName(d.name).lowercased()
        return saved.first { $0.isScreenSharing && Self.sanitizedName($0.serviceName ?? $0.name).lowercased() == key }
    }

    private static func vncAccount(_ hostID: String) -> String { "vnc:\(hostID)" }

    func vncPassword(for hostID: String) -> String? {
        Keychain.load(account: Self.vncAccount(hostID)).flatMap { String(data: $0, encoding: .utf8) }
    }

    func setVNCPassword(_ password: String?, for hostID: String) {
        if let password {
            Keychain.save(Data(password.utf8), account: Self.vncAccount(hostID))
        } else {
            Keychain.delete(account: Self.vncAccount(hostID))
        }
    }

    /// Last Mac username used to sign in (default for new hosts).
    var lastUsername: String {
        get { UserDefaults.standard.string(forKey: lastUsernameKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: lastUsernameKey) }
    }

    /// "Alex’s Laptop" → "Alexs-Laptop" (how macOS derives the Bonjour/.local host name).
    static func sanitizedName(_ name: String) -> String {
        let apostrophes: Set<Character> = ["'", "’", "‘", "`", "ʼ"]
        var out = ""
        for ch in name where !apostrophes.contains(ch) {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                out.append(ch)
            } else if out.last != "-" {
                out.append("-")
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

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
        Keychain.delete(account: Self.vncAccount(hostID))
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    /// Bonjour first, then the last address that worked, then LAN, Tailscale, hostnames.
    func endpoints(for host: SavedHost) -> [NWEndpoint] {
        if host.isScreenSharing { return screenSharingEndpoints(for: host) }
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

    /// Screen Sharing: Bonjour service, last good address, typed addresses, `<name>.local`,
    /// then a guessed Tailscale MagicDNS short name (only resolves while Tailscale is on).
    private func screenSharingEndpoints(for host: SavedHost) -> [NWEndpoint] {
        var eps: [NWEndpoint] = []
        if let d = discoveredScreenSharing(for: host) { eps.append(d.endpoint) }
        var hosts: [String] = []
        func add(_ h: String?) {
            guard let h = h?.trimmingCharacters(in: .whitespaces), !h.isEmpty,
                  !hosts.contains(where: { $0.caseInsensitiveCompare(h) == .orderedSame }) else { return }
            hosts.append(h)
        }
        add(host.lastGoodAddress)
        for kind in [HostAddress.Kind.lan, .tailscale, .hostname] {
            for a in host.addresses where a.kind == kind { add(a.host) }
        }
        // Guesses from the Bonjour name only (a typed display name may not be the Mac's name).
        let base = Self.sanitizedName(host.serviceName ?? "")
        if !base.isEmpty {
            add(base + ".local")
            add(base.lowercased())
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
