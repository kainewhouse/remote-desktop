import UIKit
import AVFoundation
import CoreMedia
import RDKit

/// Displays H.264 frames via AVSampleBufferDisplayLayer (hardware decode).
/// All decode state is confined to `videoQueue`; frames may be submitted from any thread.
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable:next force_cast
        layer as! AVSampleBufferDisplayLayer
    }

    /// Called on `videoQueue` when the decoder needs a keyframe to recover.
    var onNeedKeyframe: (() -> Void)?

    private let videoQueue = DispatchQueue(label: "rd.video", qos: .userInteractive)
    /// Our backing layer's renderer; resolved once on main, then used only on `videoQueue`.
    private var renderer: AVSampleBufferVideoRenderer!

    // videoQueue-confined state
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var generation: UInt32?
    private var waitingForKeyframe = true
    private var lastKeyframeRequest: UInt64 = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        renderer = displayLayer.sampleBufferRenderer
        displayLayer.videoGravity = .resizeAspect
        backgroundColor = .black
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Forget decoder state (new connection).
    func reset() {
        videoQueue.async { [self] in
            format = nil
            parameterSets = []
            generation = nil
            waitingForKeyframe = true
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
    }

    func enqueue(_ frame: VideoFrame) {
        videoQueue.async { [self] in process(frame) }
    }

    private func process(_ frame: VideoFrame) {
        let r: AVSampleBufferVideoRenderer = renderer
        if frame.generation != generation {
            generation = frame.generation
            format = nil
            parameterSets = []
            waitingForKeyframe = true
            r.flush()
        }
        if frame.isKeyframe, !frame.parameterSets.isEmpty, format == nil || frame.parameterSets != parameterSets {
            if let f = frame.makeFormatDescription() {
                format = f
                parameterSets = frame.parameterSets
            }
        }
        if r.status == .failed || r.requiresFlushToResumeDecoding {
            r.flush()
            waitingForKeyframe = true
            if !frame.isKeyframe { requestKeyframe() }
        }
        if waitingForKeyframe {
            guard frame.isKeyframe, format != nil else {
                requestKeyframe()
                return
            }
            waitingForKeyframe = false
        }
        guard let fmt = format, let sb = frame.makeSampleBuffer(format: fmt) else { return }
        r.enqueue(sb)
    }

    /// Throttled to one request per 500 ms.
    private func requestKeyframe() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastKeyframeRequest > 500_000_000 else { return }
        lastKeyframeRequest = now
        onNeedKeyframe?()
    }
}
