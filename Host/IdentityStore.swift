import Foundation
import RDKit

struct PairedDevice: Codable, Hashable, Identifiable {
    var id: String          // client deviceID
    var name: String
    var pairedAt: Date
}

/// Persistent host identity: hostID, 32-byte session secret and the list of paired devices.
/// Stored as JSON (0600) in ~/Library/Application Support/RemoteDesktopHost/identity.json.
/// Thread-safe: the secret is read from connection queues during handshakes.
final class IdentityStore: @unchecked Sendable {
    private struct Stored: Codable {
        var hostID: String
        var secret: Data
        var devices: [PairedDevice]
    }

    private let lock = NSLock()
    private var stored: Stored
    private let url: URL

    /// Called (on an arbitrary thread) whenever the device list or secret changes.
    var onChange: (() -> Void)?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RemoteDesktopHost", isDirectory: true)
        url = base.appendingPathComponent("identity.json")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(Stored.self, from: data),
           !s.hostID.isEmpty, s.secret.count == 32 {
            stored = s
        } else {
            stored = Stored(hostID: UUID().uuidString, secret: PairingSecret.randomSecret(), devices: [])
            Log.app.info("Created new host identity \(self.stored.hostID, privacy: .public)")
            saveLocked()
        }
    }

    var hostID: String { lock.withLock { stored.hostID } }
    var secret: Data { lock.withLock { stored.secret } }
    var devices: [PairedDevice] { lock.withLock { stored.devices } }

    func addDevice(id: String, name: String) {
        lock.withLock {
            stored.devices.removeAll { $0.id == id }
            stored.devices.append(PairedDevice(id: id, name: name, pairedAt: Date()))
            saveLocked()
        }
        onChange?()
    }

    /// Regenerates the secret, invalidating every paired device.
    func forgetAllDevices() {
        lock.withLock {
            stored.secret = PairingSecret.randomSecret()
            stored.devices = []
            saveLocked()
        }
        Log.app.notice("Forgot all devices; secret regenerated")
        onChange?()
    }

    private func saveLocked() {
        do {
            let data = try JSONEncoder().encode(stored)
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            Log.app.error("Failed to save identity: \(error.localizedDescription, privacy: .public)")
        }
    }
}
