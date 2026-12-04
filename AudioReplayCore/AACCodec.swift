import AVFoundation

enum AACCodecError: Error {
    case cannotCreateConverter
    case conversionFailed(String)
}

enum AACFormat {
    /// Raw AAC-LC format at the internal sample rate.
    static func compressed(channels: Int) -> AVAudioFormat? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: AudioConstants.sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AudioConstants.framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0)
        return AVAudioFormat(streamDescription: &asbd)
    }

    /// De-interleaved Float32 PCM at the internal sample rate.
    static func pcm(channels: Int) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: AudioConstants.sampleRate,
                      channels: AVAudioChannelCount(channels),
                      interleaved: false)
    }

    /// Upper bound of one AAC-LC packet (6144 bits per channel).
    static func maximumPacketSize(channels: Int) -> Int { 768 * channels }
}

/// Continuous AAC encoder. One instance lives for a whole capture run so that
/// segment boundaries never introduce encoder priming gaps.
final class AACEncoder {
    let channels: Int
    let pcmFormat: AVAudioFormat
    let aacFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let output: AVAudioCompressedBuffer
    private(set) var framesIn: Int64 = 0
    private(set) var packetsOut: Int64 = 0

    init(channels: Int, bitRate: Int) throws {
        guard let pcm = AACFormat.pcm(channels: channels),
              let aac = AACFormat.compressed(channels: channels),
              let converter = AVAudioConverter(from: pcm, to: aac) else {
            throw AACCodecError.cannotCreateConverter
        }
        converter.bitRate = bitRate
        self.channels = channels
        self.pcmFormat = pcm
        self.aacFormat = aac
        self.converter = converter
        let maxPacket = max(converter.maximumOutputPacketSize, AACFormat.maximumPacketSize(channels: channels))
        self.output = AVAudioCompressedBuffer(format: aac, packetCapacity: 32, maximumPacketSize: maxPacket)
    }

    var magicCookie: Data? { converter.magicCookie }

    /// Encodes `buffer` (must use `pcmFormat`). `emit` is called once per AAC packet.
    func encode(_ buffer: AVAudioPCMBuffer, emit: (UnsafeRawBufferPointer) -> Void) throws {
        guard buffer.frameLength > 0 else { return }
        framesIn += Int64(buffer.frameLength)
        try run(input: buffer, endOfStream: false, emit: emit)
    }

    /// Flushes the packets still held by the encoder. The encoder cannot be used afterwards.
    func finish(emit: (UnsafeRawBufferPointer) -> Void) throws {
        try run(input: nil, endOfStream: true, emit: emit)
    }

    private func run(input: AVAudioPCMBuffer?, endOfStream: Bool, emit: (UnsafeRawBufferPointer) -> Void) throws {
        var pending = input
        while true {
            output.packetCount = 0
            output.byteLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if let buffer = pending {
                    pending = nil
                    outStatus.pointee = .haveData
                    return buffer
                }
                outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error {
                throw AACCodecError.conversionFailed(error?.localizedDescription ?? "encoder error")
            }
            emitPackets(emit)
            if status != .haveData {
                break
            }
        }
    }

    private func emitPackets(_ emit: (UnsafeRawBufferPointer) -> Void) {
        let count = Int(output.packetCount)
        guard count > 0, let descriptions = output.packetDescriptions else { return }
        let base = UnsafeRawPointer(output.data)
        for i in 0..<count {
            let d = descriptions[i]
            emit(UnsafeRawBufferPointer(start: base + Int(d.mStartOffset), count: Int(d.mDataByteSize)))
        }
        packetsOut += Int64(count)
    }
}

/// AAC decoder fed with stored packets. A new instance is a "cold start".
final class AACDecoder {
    let channels: Int
    let pcmFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer
    private let output: AVAudioPCMBuffer
    private static let batchPackets = 32

    init(channels: Int, magicCookie: Data? = nil) throws {
        guard let pcm = AACFormat.pcm(channels: channels),
              let aac = AACFormat.compressed(channels: channels),
              let converter = AVAudioConverter(from: aac, to: pcm),
              let output = AVAudioPCMBuffer(pcmFormat: pcm,
                                            frameCapacity: AVAudioFrameCount(Self.batchPackets * AudioConstants.framesPerPacket * 2)) else {
            throw AACCodecError.cannotCreateConverter
        }
        if let magicCookie {
            converter.magicCookie = magicCookie
        }
        self.channels = channels
        self.pcmFormat = pcm
        self.converter = converter
        self.output = output
        self.input = AVAudioCompressedBuffer(format: aac,
                                             packetCapacity: AVAudioPacketCount(Self.batchPackets),
                                             maximumPacketSize: AACFormat.maximumPacketSize(channels: channels) * 2)
    }

    /// Decodes `sizes.count` packets stored back to back in `data`.
    /// `emit` receives decoded PCM (valid only during the call).
    func decode(data: UnsafeRawBufferPointer, sizes: ArraySlice<UInt32>, emit: (AVAudioPCMBuffer) -> Void) throws {
        var offset = 0
        var index = sizes.startIndex
        while index < sizes.endIndex {
            let end = min(index + Self.batchPackets, sizes.endIndex)
            var bytes = 0
            for i in index..<end { bytes += Int(sizes[i]) }
            guard bytes <= Int(input.byteCapacity) else {
                throw AACCodecError.conversionFailed("packet batch too large")
            }
            let descriptions = input.packetDescriptions!
            var start = 0
            for (n, i) in (index..<end).enumerated() {
                descriptions[n] = AudioStreamPacketDescription(mStartOffset: Int64(start),
                                                                mVariableFramesInPacket: 0,
                                                                mDataByteSize: sizes[i])
                start += Int(sizes[i])
            }
            input.data.copyMemory(from: data.baseAddress! + offset, byteCount: bytes)
            input.packetCount = AVAudioPacketCount(end - index)
            input.byteLength = UInt32(bytes)
            try run(feed: true, endOfStream: false, emit: emit)
            offset += bytes
            index = end
        }
    }

    // Note: the AAC decoder emits every frame for the packets it receives, so no
    // end-of-stream flush is needed (and sending one makes AudioConverter log a warning).

    private func run(feed: Bool, endOfStream: Bool, emit: (AVAudioPCMBuffer) -> Void) throws {
        var pending: AVAudioCompressedBuffer? = feed ? input : nil
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if let buffer = pending {
                    pending = nil
                    outStatus.pointee = .haveData
                    return buffer
                }
                outStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if status == .error {
                throw AACCodecError.conversionFailed(error?.localizedDescription ?? "decoder error")
            }
            if output.frameLength > 0 {
                emit(output)
            }
            if status != .haveData {
                break
            }
        }
    }
}

enum AACCodec {
    /// Total latency (in frames) between a PCM frame entering a fresh encoder and the
    /// same frame leaving a cold-started decoder. Measured once with an impulse so that
    /// timestamps stay sample accurate regardless of the codec implementation.
    static let codecDelayFrames: Int = measureDelay() ?? 2112

    static func measureDelay() -> Int? {
        do {
            let encoder = try AACEncoder(channels: 1, bitRate: 96_000)
            let impulseFrame = 20_000
            let totalFrames = 48_000
            guard let buffer = AVAudioPCMBuffer(pcmFormat: encoder.pcmFormat,
                                                frameCapacity: AVAudioFrameCount(totalFrames)) else { return nil }
            buffer.frameLength = AVAudioFrameCount(totalFrames)
            let samples = buffer.floatChannelData![0]
            for i in 0..<totalFrames { samples[i] = 0 }
            samples[impulseFrame] = 0.9
            var data = Data()
            var sizes: [UInt32] = []
            let collect: (UnsafeRawBufferPointer) -> Void = { packet in
                data.append(contentsOf: packet)
                sizes.append(UInt32(packet.count))
            }
            try encoder.encode(buffer, emit: collect)
            try encoder.finish(emit: collect)

            let decoder = try AACDecoder(channels: 1)
            var decoded: [Float] = []
            decoded.reserveCapacity(totalFrames + 8192)
            let append: (AVAudioPCMBuffer) -> Void = { pcm in
                decoded.append(contentsOf: UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
            }
            try data.withUnsafeBytes { raw in
                try decoder.decode(data: raw, sizes: sizes[...], emit: append)
            }
            guard let peak = decoded.indices.max(by: { abs(decoded[$0]) < abs(decoded[$1]) }) else { return nil }
            let delay = peak - impulseFrame
            return delay >= 0 && delay < 8192 ? delay : nil
        } catch {
            return nil
        }
    }
}
