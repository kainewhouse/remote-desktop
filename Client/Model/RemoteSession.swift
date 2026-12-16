import Foundation
import CoreGraphics
import RDKit

enum SessionState: Equatable {
    case connecting
    case streaming
    case reconnecting(attempt: Int)
    case failed(String)
    /// Credentials are missing or were rejected. Not retried: the UI should ask for them again.
    case needsLogin(String?)
}

struct SessionStats {
    /// Frames (fast mode) or framebuffer updates (Screen Sharing) per second.
    var fps: Double = 0
    var rateUnit = "fps"
    var mbps: Double = 0
    var rttMs: Double?
    var lastTransferMS: Double?
    var inputWriteMS: Double?
    var inputUpdateMS: Double?
    var resolution: String = "–"
    var path: String = "–"
}

/// What the viewer needs from a live session, independent of the protocol (fast mode or Screen Sharing).
/// All members are main-thread only.
protocol RemoteSession: AnyObject {
    var host: SavedHost { get }
    var state: SessionState { get }
    var stats: SessionStats { get }

    var onStateChange: ((SessionState) -> Void)? { get set }
    var onBanner: ((String) -> Void)? { get set }
    var onStats: ((SessionStats) -> Void)? { get set }

    /// Pixel size of the image being shown (for aspect-fit); nil until known.
    var contentSize: CGSize? { get }
    /// Size of the remote screen in the units `InputEvent.pointerRelative` uses.
    var pointerSpaceSize: CGSize { get }
    /// Exact remote cursor position (normalized 0–1), when the session tracks it.
    var cursorNormalized: CGPoint? { get }

    func start()
    func stop()
    func retry()
    func suspend()
    func resume()
    func send(_ event: InputEvent)

    // Optional capabilities.
    var supportsDisplayPicker: Bool { get }
    var supportsQuality: Bool { get }
    var supportsClipboard: Bool { get }
    var displays: [DisplayInfo] { get }
    var currentDisplayID: UInt32? { get }
    func selectDisplay(_ id: UInt32)
    func setQuality(_ preset: QualityPreset)
    /// Puts text on the remote clipboard.
    func sendClipboard(_ text: String)
}

extension RemoteSession {
    var cursorNormalized: CGPoint? { nil }
    var supportsDisplayPicker: Bool { false }
    var supportsQuality: Bool { false }
    var supportsClipboard: Bool { false }
    var displays: [DisplayInfo] { [] }
    var currentDisplayID: UInt32? { nil }
    func selectDisplay(_ id: UInt32) {}
    func setQuality(_ preset: QualityPreset) {}
    func sendClipboard(_ text: String) {}
}
