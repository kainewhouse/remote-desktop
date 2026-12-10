import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import RDKit

/// Captures one display with ScreenCaptureKit, encodes H.264 and sends frames over one
/// client connection. One instance per (connection, startStream); a new startStream
/// replaces it.
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Below this many pending bytes we're allowed to send the recovery keyframe.
    private static let lowWaterBytes = 256 * 1024
    private static let maxEncodedPixels = 4096 * 2304   // H.264 level 5.x frame-size limit
    private static let maxEncodedWidth = 4096

    let config: StreamConfig
    let generation: UInt32
    let displayID: CGDirectDisplayID
    let display: DisplayInfo
    let encodedWidth: Int
    let encodedHeight: Int

    /// Called (on the capture queue) if the stream fails after starting.
    var onError: ((String) -> Void)?

    private let connection: RDConnection
    private let queue = DispatchQueue(label: "rd.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: VideoEncoder?
    private let fps: Int
    private let bitrateKbps: Int

    // Shared between capture queue and VT output thread.
    private let lock = NSLock()
    private var stopped = false
    private var needKeyframe = true          // force a keyframe at the next encode
    private var dropUntilKeyframe = true     // discard P-frames until a keyframe gets through
    private var sentFrames = 0
    private var droppedFrames = 0
    private var holdsKeepAwake = false

    // Capture-queue only.
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.zero
    private var frameSerial = 0
    private var retryScheduled = false

    init(connection: RDConnection, config: StreamConfig, generation: UInt32) {
        self.connection = connection
        self.config = config
        self.generation = generation
        self.displayID = Displays.resolve(config.displayID)
        self.display = Displays.info(for: displayID)
        self.fps = min(max(config.fps, 1), 120)
        self.bitrateKbps = min(max(config.bitrateKbps, 250), 200_000)

        var w = display.pixelWidth, h = display.pixelHeight
        let maxW = config.maxWidth > 0 ? min(config.maxWidth, Self.maxEncodedWidth) : Self.maxEncodedWidth
        if w > maxW { h = h * maxW / w; w = maxW }
        if w * h > Self.maxEncodedPixels {
            let s = (Double(Self.maxEncodedPixels) / Double(w * h)).squareRoot()
            w = Int(Double(w) * s); h = Int(Double(h) * s)
        }
        encodedWidth = max(2, w & ~1)
        encodedHeight = max(2, h & ~1)
        super.init()
    }

    var info: StreamInfo {
        StreamInfo(generation: generation, display: display, encodedWidth: encodedWidth, encodedHeight: encodedHeight)
    }

    // MARK: Lifecycle

    /// `ready` is called right before capture starts (send streamStarted from it so it
    /// precedes all frames); `failed` with a user-facing message otherwise.
    func start(ready: @escaping (StreamInfo) -> Void, failed: @escaping (String) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [self] content, error in
            queue.async { [self] in
                guard !isStopped else { return }
                guard let content else {
                    Log.stream.error("SCShareableContent failed: \(error?.localizedDescription ?? "nil", privacy: .public)")
                    failed(CGPreflightScreenCaptureAccess()
                           ? "Screen capture unavailable: \(error?.localizedDescription ?? "unknown error")"
                           : "Screen Recording permission not granted on the Mac")
                    return
                }
                guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                    failed("No display available to capture")
                    return
                }
                do {
                    encoder = try VideoEncoder(width: encodedWidth, height: encodedHeight, fps: fps, bitrateKbps: bitrateKbps)
                } catch {
                    failed(error.localizedDescription)
                    return
                }
                encoder?.onEncoded = { [weak self] sb in self?.handleEncoded(sb) }
                encoder?.onError = { [weak self] _ in
                    guard let self else { return }
                    self.lock.withLock { self.needKeyframe = true }
                }

                let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = encodedWidth
                cfg.height = encodedHeight
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
                cfg.showsCursor = true
                cfg.queueDepth = 3
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                cfg.colorSpaceName = CGColorSpace.sRGB
                cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
                cfg.capturesAudio = false

                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                do {
                    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                } catch {
                    failed("Could not start capture: \(error.localizedDescription)")
                    return
                }
                stream = s
                ready(info)
                lock.withLock { holdsKeepAwake = true }
                KeepAwake.shared.acquire()
                Log.stream.notice("Stream gen \(self.generation) starting: display \(self.displayID) \(self.encodedWidth)x\(self.encodedHeight) @\(self.fps)fps \(self.bitrateKbps)kbps")
                s.startCapture { [weak self] error in
                    guard let self, let error else { return }
                    Log.stream.error("startCapture failed: \(error.localizedDescription, privacy: .public)")
                    self.queue.async {
                        let msg = CGPreflightScreenCaptureAccess()
                            ? "Screen capture failed: \(error.localizedDescription)"
                            : "Screen Recording permission not granted on the Mac"
                        self.onError?(msg)
                    }
                }
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stop() {
        let (wasStopped, release, sent, dropped) = lock.withLock { () -> (Bool, Bool, Int, Int) in
            let r = (stopped, holdsKeepAwake, sentFrames, droppedFrames)
            stopped = true
            holdsKeepAwake = false
            return r
        }
        guard !wasStopped else { return }
        if release { KeepAwake.shared.release() }
        Log.stream.notice("Stream gen \(self.generation) stopped (sent \(sent), dropped \(dropped))")
        queue.async { [self] in
            if let s = stream {
                stream = nil
                try? s.removeStreamOutput(self, type: .screen)
                s.stopCapture { _ in }
            }
            encoder?.invalidate()
            encoder = nil
            lastPixelBuffer = nil
        }
    }

    /// Client asked for a keyframe. If the screen is static (no new frames), re-encode
    /// the last captured frame so the client still gets a picture.
    func requestKeyframe() {
        lock.withLock { needKeyframe = true }
        queue.async { [self] in
            let serial = frameSerial
            queue.asyncAfter(deadline: .now() + 0.1) { [self] in
                guard frameSerial == serial, lock.withLock({ needKeyframe }) else { return }
                encodeLast()
            }
        }
    }

    // MARK: SCStreamOutput / Delegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !isStopped, sb.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        frameSerial &+= 1
        lastPixelBuffer = pb
        encode(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopped else { return }
        Log.stream.error("SCStream stopped with error: \(error.localizedDescription, privacy: .public)")
        queue.async { [self] in onError?("Screen capture stopped: \(error.localizedDescription)") }
    }

    // MARK: Encoding (capture queue)

    private func encodeLast() {
        guard !isStopped, let pb = lastPixelBuffer else { return }
        encode(pb)
    }

    private func encode(_ pb: CVPixelBuffer) {
        guard let encoder else { return }
        let force = lock.withLock { needKeyframe }
        if force && connection.pendingSendBytes > Self.lowWaterBytes {
            // Network still congested; wait for it to drain before the recovery keyframe.
            scheduleRetry()
            return
        }
        if force { lock.withLock { needKeyframe = false } }

        var pts = CMClockGetTime(CMClockGetHostTimeClock())
        if pts <= lastPTS { pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1_000_000)) }
        lastPTS = pts
        if !encoder.encode(pb, pts: pts, duration: CMTime(value: 1, timescale: CMTimeScale(fps)), forceKeyframe: force), force {
            lock.withLock { needKeyframe = true }
        }
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + 0.03) { [self] in
            retryScheduled = false
            // Still owed a keyframe (a newer frame may already have delivered it).
            guard lock.withLock({ needKeyframe }) else { return }
            encodeLast()
        }
    }

    // MARK: Output (VideoToolbox thread)

    private func handleEncoded(_ sb: CMSampleBuffer) {
        guard let frame = VideoFrame.from(sampleBuffer: sb, codec: .h264, generation: generation) else { return }
        let skip: Bool = lock.withLock { stopped || (dropUntilKeyframe && !frame.isKeyframe) }
        if skip { return }
        if connection.sendVideo(frame) {
            let recovered: Bool = lock.withLock {
                sentFrames += 1
                if frame.isKeyframe && dropUntilKeyframe { dropUntilKeyframe = false; return droppedFrames > 0 }
                return false
            }
            if recovered { Log.stream.info("Stream gen \(self.generation) recovered with keyframe") }
        } else {
            let first: Bool = lock.withLock {
                droppedFrames += 1
                let wasDropping = dropUntilKeyframe
                dropUntilKeyframe = true
                needKeyframe = true
                return !wasDropping
            }
            if first { Log.stream.info("Backpressure: dropping frames (pending \(self.connection.pendingSendBytes) bytes)") }
            // The screen may go static; make sure a recovery keyframe is attempted anyway.
            queue.async { [self] in scheduleRetry() }
        }
    }
}
