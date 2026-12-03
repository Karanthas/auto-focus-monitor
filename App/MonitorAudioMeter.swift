import Foundation
import AudioToolbox

struct MonitorAudioLevels: Equatable {
    let channels: [Float]
    let received: Double
}

// Decodes the SDK camera AAC on a separate bounded lane; it never plays or records audio.
final class MonitorAudioMeter {
    private struct Ticket {
        let epoch: UInt64
        let revision: UInt64
        let parameters: CameraAudioParameters
        let received: Double
    }

    private let queue = DispatchQueue(label: "seemo.audio-meter")
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0
    private var active = false
    private var parameters: CameraAudioParameters?
    private var queued = 0
    private var latest: (MonitorAudioLevels, UInt64)?

    private var workerRevision: UInt64 = 0
    private var framer = ADTSFramer()
    private var decoder: AACFloatDecoder?
    private var accumulated: [Float] = []
    private var accumulatedPCM = false
    private var lastPublished = -Double.infinity

    private static let maximumQueuedPackets = 4
    private static let publishInterval = 0.1
    private static let freshness = 0.8

    func begin(epoch value: UInt64) {
        lock.lock()
        epoch = value; revision &+= 1; active = true; parameters = nil; latest = nil
        lock.unlock()
    }

    var inputParameters: CameraAudioParameters? {
        lock.lock(); defer { lock.unlock() }; return parameters
    }

    @discardableResult
    func update(_ value: CameraAudioParameters, epoch: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active, self.epoch == epoch, parameters != value else { return false }
        parameters = value; revision &+= 1; latest = nil
        return true
    }

    func receive(_ bytes: NSMutableData, epoch: UInt64, received: Double) {
        guard let ticket = reserve(bytes: bytes.length, epoch: epoch, received: received) else { return }
        let owned = Data(bytes: bytes.bytes, count: bytes.length)
        queue.async { [weak self] in
            defer { self?.release() }
            self?.consume(owned, ticket: ticket)
        }
    }

    func levels(now: Double) -> MonitorAudioLevels? {
        lock.lock(); defer { lock.unlock() }
        guard active, now.isFinite, let (value, valueRevision) = latest,
              valueRevision == revision, now >= value.received,
              now - value.received <= Self.freshness else { return nil }
        return value
    }

    func invalidate(epoch: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard active, self.epoch == epoch else { return }
        revision &+= 1; latest = nil
    }

    func clearFormat(epoch: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard active, self.epoch == epoch else { return }
        parameters = nil; revision &+= 1; latest = nil
    }

    func close() {
        lock.lock()
        active = false; parameters = nil; revision &+= 1; latest = nil
        lock.unlock()
    }

    private func reserve(bytes size: Int, epoch: UInt64, received: Double) -> Ticket? {
        lock.lock(); defer { lock.unlock() }
        guard active, self.epoch == epoch, received.isFinite, size > 0,
              size <= ADTSFramer.maximumInputBytes, let parameters, parameters.supportsADTS else { return nil }
        guard queued < Self.maximumQueuedPackets else {
            revision &+= 1; latest = nil
            return nil
        }
        queued += 1
        return Ticket(epoch: epoch, revision: revision, parameters: parameters, received: received)
    }

    private func release() {
        lock.lock(); queued = max(0, queued - 1); lock.unlock()
    }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active && epoch == ticket.epoch && revision == ticket.revision && parameters == ticket.parameters
    }

    private func invalidate(_ ticket: Ticket) {
        lock.lock(); defer { lock.unlock() }
        guard active, epoch == ticket.epoch, revision == ticket.revision,
              parameters == ticket.parameters else { return }
        revision &+= 1; latest = nil
    }

    private func consume(_ bytes: Data, ticket: Ticket) {
        guard isCurrent(ticket) else { return }
        if workerRevision != ticket.revision {
            workerRevision = ticket.revision; framer = ADTSFramer(); decoder = nil
            accumulated = Array(repeating: 0, count: Int(ticket.parameters.channels))
            accumulatedPCM = false; lastPublished = -.infinity
        }
        do {
            let frames = try framer.feed(bytes, parameters: ticket.parameters)
            guard isCurrent(ticket), !frames.isEmpty else { return }
            if decoder == nil { decoder = try AACFloatDecoder(parameters: ticket.parameters) }
            for frame in frames {
                guard isCurrent(ticket) else { return }
                let headerBytes = frame.count > 1 && frame[frame.startIndex + 1] & 1 == 1 ? 7 : 9
                let peaks = try decoder?.decode(Data(frame.dropFirst(headerBytes))) ?? []
                guard peaks.count == accumulated.count else { continue }
                accumulatedPCM = true
                for index in peaks.indices { accumulated[index] = max(accumulated[index], peaks[index]) }
            }
            guard ticket.received - lastPublished >= Self.publishInterval,
                  accumulatedPCM else { return }
            let dbfs = accumulated.map { min(0, max(-60, 20 * log10(max($0, 0.001)))) }
            lock.lock()
            if active, epoch == ticket.epoch, revision == ticket.revision, parameters == ticket.parameters {
                latest = (MonitorAudioLevels(channels: dbfs, received: ticket.received), ticket.revision)
                lastPublished = ticket.received
                accumulated = Array(repeating: 0, count: accumulated.count)
                accumulatedPCM = false
            }
            lock.unlock()
        } catch {
            invalidate(ticket)
        }
    }
}

private final class AACFloatDecoder {
    private let converter: AudioConverterRef
    private let channels: Int
    private var samples: [Float]

    init(parameters: CameraAudioParameters) throws {
        channels = Int(parameters.channels)
        var source = AudioStreamBasicDescription(mSampleRate: Double(parameters.sampleRate),
                                                 mFormatID: kAudioFormatMPEG4AAC,
                                                 mFormatFlags: 0,
                                                 mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                                 mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
                                                 mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(mSampleRate: Double(parameters.sampleRate),
                                                 mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                                                 mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
                                                 mFramesPerPacket: 1,
                                                 mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
                                                 mChannelsPerFrame: UInt32(channels),
                                                 mBitsPerChannel: 32, mReserved: 0)
        var sourceSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let sourceStatus = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &sourceSize, &source)
        guard sourceStatus == noErr else { throw MonitorAudioError.converter(sourceStatus) }
        var value: AudioConverterRef?
        let status = AudioConverterNew(&source, &output, &value)
        guard status == noErr, let value else { throw MonitorAudioError.converter(status) }
        converter = value
        samples = Array(repeating: 0, count: 1024 * channels)
    }

    deinit { AudioConverterDispose(converter) }

    func decode(_ packet: Data) throws -> [Float] {
        guard !packet.isEmpty else { return [] }
        let input = AACPacketInput(packet, channels: channels)
        var outputPackets: UInt32 = 1024
        var buffers = AudioBufferList(mNumberBuffers: 1,
                                      mBuffers: AudioBuffer(mNumberChannels: UInt32(channels),
                                                            mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
                                                            mData: nil))
        let status = samples.withUnsafeMutableBytes { storage -> OSStatus in
            buffers.mBuffers.mData = storage.baseAddress
            return AudioConverterFillComplexBuffer(converter, monitorAACInputProc,
                                                   Unmanaged.passUnretained(input).toOpaque(),
                                                   &outputPackets, &buffers, nil)
        }
        guard status == noErr || status == MonitorAudioError.moreInput,
              outputPackets > 0 else {
            if status == noErr || status == MonitorAudioError.moreInput { return [] }
            throw MonitorAudioError.converter(status)
        }
        let count = min(Int(outputPackets) * channels, Int(buffers.mBuffers.mDataByteSize) / MemoryLayout<Float>.size)
        var peaks = Array(repeating: Float(0), count: channels)
        for index in 0..<count {
            let value = abs(samples[index])
            if value.isFinite { peaks[index % channels] = max(peaks[index % channels], value) }
        }
        return peaks
    }
}

private final class AACPacketInput {
    let bytes: UnsafeMutableRawPointer
    let count: Int
    let channels: UInt32
    let description: UnsafeMutablePointer<AudioStreamPacketDescription>
    var consumed = false

    init(_ data: Data, channels: Int) {
        count = data.count; self.channels = UInt32(channels)
        bytes = .allocate(byteCount: data.count, alignment: MemoryLayout<UInt8>.alignment)
        data.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: data.count)
        description = .allocate(capacity: 1)
        description.initialize(to: AudioStreamPacketDescription(mStartOffset: 0,
                                                                mVariableFramesInPacket: 0,
                                                                mDataByteSize: UInt32(data.count)))
    }

    deinit {
        bytes.deallocate(); description.deinitialize(count: 1); description.deallocate()
    }
}

private let monitorAACInputProc: AudioConverterComplexInputDataProc = { _, packets, buffers, descriptions, userData in
    guard let userData else { packets.pointee = 0; return MonitorAudioError.moreInput }
    let input = Unmanaged<AACPacketInput>.fromOpaque(userData).takeUnretainedValue()
    guard !input.consumed else { packets.pointee = 0; return MonitorAudioError.moreInput }
    input.consumed = true; packets.pointee = 1
    buffers.pointee.mNumberBuffers = 1
    buffers.pointee.mBuffers = AudioBuffer(mNumberChannels: input.channels,
                                           mDataByteSize: UInt32(input.count),
                                           mData: input.bytes)
    descriptions?.pointee = input.description
    return noErr
}

private enum MonitorAudioError: Error {
    static let moreInput = OSStatus(bitPattern: 0x6d6f7265) // 'more'
    case converter(OSStatus)
}
