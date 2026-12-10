import Foundation
import VideoToolbox
import CoreMedia

/// Low-latency hardware H.264 encoder (VTCompressionSession).
final class VideoEncoder {
    let width: Int
    let height: Int
    private var session: VTCompressionSession?
    /// Called on a VideoToolbox thread for every encoded frame.
    var onEncoded: ((CMSampleBuffer) -> Void)?
    var onError: ((OSStatus) -> Void)?

    init(width: Int, height: Int, fps: Int, bitrateKbps: Int) throws {
        self.width = width
        self.height = height

        let specs: [[CFString: Any]?] = [
            [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true],
            [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true],
            nil,
        ]
        var created: VTCompressionSession?
        var lastStatus: OSStatus = noErr
        var lowLatency = false
        for (i, spec) in specs.enumerated() {
            var s: VTCompressionSession?
            lastStatus = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                    codecType: kCMVideoCodecType_H264,
                                                    encoderSpecification: spec as CFDictionary?,
                                                    imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                    outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if lastStatus == noErr, let s {
                created = s
                lowLatency = i == 0
                if i > 0 { Log.stream.warning("Encoder: low-latency spec unavailable, using fallback #\(i)") }
                break
            }
        }
        guard let session = created else {
            Log.stream.error("VTCompressionSessionCreate failed: \(lastStatus)")
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(lastStatus),
                          userInfo: [NSLocalizedDescriptionKey: "Could not create H.264 encoder (\(lastStatus))"])
        }
        self.session = session

        func set(_ key: CFString, _ value: Any) -> Bool {
            let st = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if st != noErr { Log.stream.debug("Encoder property \(key as String, privacy: .public) not set: \(st)") }
            return st == noErr
        }
        _ = set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        _ = set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        if !set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel) {
            if !set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel) {
                _ = set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel)
            }
        }
        let bps = bitrateKbps * 1000
        _ = set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bps))
        _ = set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: Double(bps) / 8 * 1.5), NSNumber(value: 1.0)] as CFArray)
        _ = set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 600))
        _ = set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        _ = set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
        _ = set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue!)
        _ = set(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        _ = set(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        _ = set(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
        Log.stream.info("Encoder ready \(width)x\(height) @\(fps)fps \(bitrateKbps)kbps lowLatency=\(lowLatency)")
    }

    deinit { invalidate() }

    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime, forceKeyframe: Bool) -> Bool {
        guard let session else { return false }
        let props: CFDictionary? = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                     duration: duration, frameProperties: props,
                                                     infoFlagsOut: nil) { [weak self] status, flags, sb in
            guard let self else { return }
            if status != noErr {
                Log.stream.error("Encode callback error: \(status)")
                self.onError?(status)
                return
            }
            if flags.contains(.frameDropped) {
                Log.stream.debug("Encoder dropped a frame")
                return
            }
            if let sb { self.onEncoded?(sb) }
        }
        if status != noErr {
            Log.stream.error("VTCompressionSessionEncodeFrame failed: \(status)")
            return false
        }
        return true
    }

    func invalidate() {
        guard let s = session else { return }
        session = nil
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(s)
    }
}
