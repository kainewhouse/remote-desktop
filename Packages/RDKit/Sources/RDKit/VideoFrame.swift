import Foundation
import CoreMedia

/// Binary video frame: u8 codec, u8 flags, u32 generation, u64 ptsMicros,
/// u16 paramSetCount, [u16 len + bytes]*, then AVCC (4-byte length-prefixed) NAL data.
public struct VideoFrame: Sendable {
    public var codec: VideoCodec
    public var isKeyframe: Bool
    public var generation: UInt32
    public var ptsMicros: UInt64
    public var parameterSets: [Data]
    public var data: Data

    public init(codec: VideoCodec, isKeyframe: Bool, generation: UInt32, ptsMicros: UInt64, parameterSets: [Data], data: Data) {
        self.codec = codec; self.isKeyframe = isKeyframe; self.generation = generation
        self.ptsMicros = ptsMicros; self.parameterSets = parameterSets; self.data = data
    }

    public func encoded() -> Data {
        var out = Data(capacity: data.count + 32 + parameterSets.reduce(0) { $0 + $1.count + 2 })
        out.append(codec.rawValue)
        out.append(isKeyframe ? 1 : 0)
        out.appendBE(generation)
        out.appendBE(ptsMicros)
        out.appendBE(UInt16(parameterSets.count))
        for ps in parameterSets {
            out.appendBE(UInt16(ps.count))
            out.append(ps)
        }
        out.append(data)
        return out
    }

    public static func decode(_ bytes: Data) throws -> VideoFrame {
        var r = ByteReader(bytes)
        guard let codec = VideoCodec(rawValue: try r.read(UInt8.self)) else { throw RDError.malformed("codec") }
        let flags = try r.read(UInt8.self)
        let gen = try r.read(UInt32.self)
        let pts = try r.read(UInt64.self)
        let n = Int(try r.read(UInt16.self))
        var sets: [Data] = []
        for _ in 0..<n {
            let len = Int(try r.read(UInt16.self))
            sets.append(try r.readBytes(len))
        }
        return VideoFrame(codec: codec, isKeyframe: flags & 1 != 0, generation: gen, ptsMicros: pts, parameterSets: sets, data: r.readRest())
    }
}

// MARK: - CoreMedia bridging

public extension VideoFrame {
    /// Build from an encoder output sample buffer (AVCC format).
    static func from(sampleBuffer sb: CMSampleBuffer, codec: VideoCodec, generation: UInt32) -> VideoFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        var sets: [Data] = []
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sb) {
            sets = parameterSets(of: fmt, codec: codec)
        }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { ptr -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: ptr.baseAddress!)
        }
        guard status == noErr else { return nil }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let micros = pts.isValid ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : 0
        return VideoFrame(codec: codec, isKeyframe: isKey, generation: generation, ptsMicros: micros, parameterSets: sets, data: data)
    }

    static func parameterSets(of fmt: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var count = 0
        var sets: [Data] = []
        switch codec {
        case .h264:
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        case .hevc:
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr else { return [] }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        }
        return sets
    }

    /// Create a format description from this (key)frame's parameter sets.
    func makeFormatDescription() -> CMVideoFormatDescription? {
        guard !parameterSets.isEmpty else { return nil }
        var fmt: CMVideoFormatDescription?
        let status: OSStatus = withPointers(parameterSets) { ptrs, sizes in
            switch codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            }
        }
        return status == noErr ? fmt : nil
    }

    /// Wrap NAL data into a CMSampleBuffer marked display-immediately.
    func makeSampleBuffer(format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let len = data.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        let copyStatus = data.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(with: ptr.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: len)
        }
        guard copyStatus == noErr else { return nil }
        var sb: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(ptsMicros), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = len
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !isKeyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sb
    }
}

private func withPointers<R>(_ datas: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
    // Copy into contiguous stable buffers for the duration of the call.
    let buffers = datas.map { d -> UnsafeMutablePointer<UInt8> in
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, d.count))
        d.copyBytes(to: p, count: d.count)
        return p
    }
    defer { buffers.forEach { $0.deallocate() } }
    return body(buffers.map { UnsafePointer($0) }, datas.map(\.count))
}
