import Foundation

public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let shift   = Modifiers(rawValue: 1 << 0)
    public static let control = Modifiers(rawValue: 1 << 1)
    public static let option  = Modifiers(rawValue: 1 << 2)
    public static let command = Modifiers(rawValue: 1 << 3)
    public static let function = Modifiers(rawValue: 1 << 4)
    public static let capsLock = Modifiers(rawValue: 1 << 5)
}

public enum MouseButton: String, Codable, Sendable {
    case left, right, middle
}

public enum ScrollPhase: String, Codable, Sendable {
    case none, began, changed, ended, momentum
}

public enum InputEvent: Codable, Sendable, Equatable {
    /// Normalized 0...1 within the currently streamed display.
    case pointerAbsolute(x: Double, y: Double)
    /// Relative movement in display points.
    case pointerRelative(dx: Double, dy: Double)
    case button(MouseButton, down: Bool, clickCount: Int, modifiers: Modifiers)
    /// Scroll deltas in points (positive dy = content moves down / scroll up, matching CGEvent pixel units).
    case scroll(dx: Double, dy: Double, phase: ScrollPhase)
    case key(code: UInt16, down: Bool, modifiers: Modifiers)
    /// Convenience: press+release with modifiers.
    case keyTap(code: UInt16, modifiers: Modifiers)
    case text(String)
}

public struct DisplayInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: UInt32
    public var name: String
    public var pointWidth: Int
    public var pointHeight: Int
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var isMain: Bool

    public init(id: UInt32, name: String, pointWidth: Int, pointHeight: Int, pixelWidth: Int, pixelHeight: Int, isMain: Bool) {
        self.id = id; self.name = name; self.pointWidth = pointWidth; self.pointHeight = pointHeight
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.isMain = isMain
    }
}

public struct HostAddress: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case lan, tailscale, hostname }
    public var host: String
    public var kind: Kind
    public init(host: String, kind: Kind) { self.host = host; self.kind = kind }
}

public struct HostInfo: Codable, Sendable {
    public var hostID: String
    public var hostName: String
    public var port: UInt16
    public var addresses: [HostAddress]
    public var displays: [DisplayInfo]
    public var screenRecordingGranted: Bool
    public var accessibilityGranted: Bool

    public init(hostID: String, hostName: String, port: UInt16, addresses: [HostAddress], displays: [DisplayInfo], screenRecordingGranted: Bool, accessibilityGranted: Bool) {
        self.hostID = hostID; self.hostName = hostName; self.port = port; self.addresses = addresses
        self.displays = displays; self.screenRecordingGranted = screenRecordingGranted; self.accessibilityGranted = accessibilityGranted
    }
}

public struct ClientInfo: Codable, Sendable {
    public var deviceID: String
    public var deviceName: String
    public var appVersion: String
    public init(deviceID: String, deviceName: String, appVersion: String) {
        self.deviceID = deviceID; self.deviceName = deviceName; self.appVersion = appVersion
    }
}

public struct PairResult: Codable, Sendable {
    public var hostID: String
    public var hostName: String
    public var secret: Data
    public var port: UInt16
    public var addresses: [HostAddress]
    public init(hostID: String, hostName: String, secret: Data, port: UInt16, addresses: [HostAddress]) {
        self.hostID = hostID; self.hostName = hostName; self.secret = secret; self.port = port; self.addresses = addresses
    }
}

public enum VideoCodec: UInt8, Codable, Sendable {
    case h264 = 0
    case hevc = 1
}

public struct StreamConfig: Codable, Sendable, Equatable {
    /// nil = main display
    public var displayID: UInt32?
    /// Max encoded width in pixels (height follows aspect). 0 = native.
    public var maxWidth: Int
    public var fps: Int
    public var bitrateKbps: Int
    public var codec: VideoCodec

    public init(displayID: UInt32? = nil, maxWidth: Int = 1920, fps: Int = 60, bitrateKbps: Int = 8000, codec: VideoCodec = .h264) {
        self.displayID = displayID; self.maxWidth = maxWidth; self.fps = fps; self.bitrateKbps = bitrateKbps; self.codec = codec
    }

    public static let low = StreamConfig(maxWidth: 1280, fps: 30, bitrateKbps: 2500)
    public static let balanced = StreamConfig(maxWidth: 1920, fps: 60, bitrateKbps: 8000)
    public static let high = StreamConfig(maxWidth: 0, fps: 60, bitrateKbps: 20000)
}

public struct StreamInfo: Codable, Sendable {
    public var generation: UInt32
    public var display: DisplayInfo
    public var encodedWidth: Int
    public var encodedHeight: Int
    public init(generation: UInt32, display: DisplayInfo, encodedWidth: Int, encodedHeight: Int) {
        self.generation = generation; self.display = display; self.encodedWidth = encodedWidth; self.encodedHeight = encodedHeight
    }
}

public enum ControlMessage: Codable, Sendable {
    // client -> host
    case clientInfo(ClientInfo)
    case startStream(StreamConfig)
    case stopStream
    case requestKeyframe
    case input(InputEvent)
    case ping(UInt64)
    // host -> client
    case hostInfo(HostInfo)
    case pairResult(PairResult)
    case streamStarted(StreamInfo)
    case pong(UInt64)
    case error(String)
    // both
    case clipboard(String)
}

/// Payload types inside a sealed frame.
public enum PayloadType: UInt8 {
    case control = 1
    case video = 2
}
