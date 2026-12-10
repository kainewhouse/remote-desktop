import AppKit
import CoreGraphics
import SystemConfiguration
import RDKit

/// Display enumeration via CoreGraphics (safe from any thread), with names from NSScreen
/// cached on the main thread.
enum Displays {
    private static let lock = NSLock()
    private static var names: [CGDirectDisplayID: String] = [:]

    /// Call on the main thread at launch and when screen parameters change.
    static func refreshNames() {
        var map: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                map[CGDirectDisplayID(num.uint32Value)] = screen.localizedName
            }
        }
        lock.withLock { names = map }
    }

    static func activeIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func info(for id: CGDirectDisplayID) -> DisplayInfo {
        let bounds = CGDisplayBounds(id)
        var pw = Int(CGDisplayPixelsWide(id)), ph = Int(CGDisplayPixelsHigh(id))
        if let mode = CGDisplayCopyDisplayMode(id) {
            pw = mode.pixelWidth
            ph = mode.pixelHeight
        }
        let name = lock.withLock { names[id] } ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)")
        return DisplayInfo(id: id, name: name,
                           pointWidth: Int(bounds.width), pointHeight: Int(bounds.height),
                           pixelWidth: pw, pixelHeight: ph,
                           isMain: id == CGMainDisplayID())
    }

    static func all() -> [DisplayInfo] {
        activeIDs().map(info(for:)).sorted { $0.isMain && !$1.isMain }
    }

    /// Resolves a requested display ID (nil = main) to an active display.
    static func resolve(_ requested: UInt32?) -> CGDirectDisplayID {
        if let r = requested, activeIDs().contains(r) { return r }
        return CGMainDisplayID()
    }
}

enum HostNames {
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    static var localHostName: String? {
        (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" }
    }

    /// LAN + Tailscale IPv4 addresses plus the Bonjour .local hostname.
    static func addresses() -> [HostAddress] {
        var list = NetworkInterfaces.ipv4Addresses()
        if let h = localHostName { list.append(HostAddress(host: h, kind: .hostname)) }
        return list
    }
}
