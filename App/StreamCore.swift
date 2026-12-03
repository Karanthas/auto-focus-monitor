import Foundation
import Darwin

enum StreamLimits {
    static let packetBytes = 1_048_576
    static let queuedBytes = 8_388_608
    static let queuedPackets = 12
    static let accessUnitBytes = 4_194_304
    static let parameterBytes = 65_536
    static let logBytes = 2_097_152
    static let freeDiskBytes = 32_000_000
}

struct MediaStamp: Equatable {
    let rawPTS: UInt64
    let flipped: Bool
    let received: Double
}

struct CameraAudioParameters: Equatable {
    let codec: Int32
    let sampleRate: Int32
    let channels: Int32
    let channelBits: Int32
    let samplesPerPacket: Int32
    var supportsADTS: Bool {
        [37, 42].contains(codec) && [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000, 64000, 88200, 96000].contains(sampleRate)
            && (1...2).contains(channels) && (0...32).contains(channelBits) && samplesPerPacket == 1024
    }
    var fields: [String: Any] {
        ["codecRaw": codec, "sampleRate": sampleRate, "channels": channels, "sdkChannelBits": channelBits,
         "samplesPerPacket": samplesPerPacket, "effectiveSourceBits": "unknown; compressed AAC ASBD bits=0"]
    }
}

// Bounded AAC-LC ADTS framing for the live audio meter.
struct ADTSFramer {
    static let maximumInputBytes = 262_144
    private var pending = Data()
    private var identity: [Int]?
    mutating func feed(_ bytes: Data, parameters: CameraAudioParameters) throws -> [Data] {
        guard parameters.supportsADTS, bytes.count <= Self.maximumInputBytes,
              pending.count + bytes.count <= Self.maximumInputBytes + 8191 else { throw StreamError.invalid("unsupported SDK audio parameters or oversized audio") }
        pending.append(bytes)
        var frames: [Data] = []
        while pending.count >= 7 {
            let h = Array(pending.prefix(7))
            let profile = Int(h[2] >> 6) + 1, rateIndex = Int((h[2] >> 2) & 15)
            let rates = [96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350]
            let channels = Int(h[2] & 1) * 4 + Int(h[3] >> 6)
            let header = h[1] & 1 == 1 ? 7 : 9
            let length = Int(h[3] & 3) * 2048 + Int(h[4]) * 8 + Int(h[5] >> 5)
            guard h[0] == 255, h[1] & 0xf6 == 0xf0, profile == 2, rateIndex < rates.count,
                  channels == parameters.channels, rates[rateIndex] == parameters.sampleRate,
                  length > header, length <= 8191, h[6] & 3 == 0 else { throw StreamError.invalid("unknown/unsupported ADTS or SDK format mismatch") }
            let current = [Int(h[1] & 8), profile, rateIndex, channels]
            guard identity == nil || identity == current else { throw StreamError.invalid("ADTS format changed") }
            identity = current
            guard pending.count >= length else { break }
            frames.append(Data(pending.prefix(length))); pending = Data(pending.dropFirst(length))
        }
        return frames
    }
}

// Shared by the SDK's several callback threads. Reserve BEFORE copying/dispatching.
struct VideoInputParameters: Equatable {
    let width: Int32
    let height: Int32
    let fps: Int32
    let decimal: Bool
    let showFPS: String
    let codec: Int32
    var fields: [String: Any] {
        ["width": width, "height": height, "fps": fps, "decimal": decimal, "showFPS": showFPS,
         "codecRaw": codec, "source": "BCVideoParam", "bitDepth": "unknown", "color": "unknown"]
    }
}

final class StreamAdmission {
    struct Token: Equatable {
        let epoch: UInt64
        let revision: UInt64
        let id: UInt64
    }
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0
    private var serial: UInt64 = 0
    private var active = false
    private var signal: Bool? = nil
    private var leases: [UInt64: Int] = [:]
    private var bytes = 0
    private var received = 0
    private var rejected = 0
    private var highPackets = 0
    private var highBytes = 0
    private var videoInput: VideoInputParameters?
    private var inputConfirmed = false
    private var signalSource = "unknown; no valid-signal event yet"
    private var reason = "start"
    private var recoveryScheduled = false
    private var oldEpochRejected = 0

    func start() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        epoch &+= 1; revision &+= 1; active = true; signal = nil
        leases.removeAll(); bytes = 0; received = 0; rejected = 0
        highPackets = 0; highBytes = 0
        videoInput = nil; inputConfirmed = false; signalSource = "unknown; no valid-signal event yet"
        reason = "start"; recoveryScheduled = false; oldEpochRejected = 0
        return epoch
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        active = false; signal = nil; revision &+= 1; videoInput = nil; inputConfirmed = false
    }
    func isActive(_ value: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active && epoch == value
    }
    @discardableResult func discontinuity(_ value: UInt64, signal newSignal: Bool? = nil, source: String? = nil,
                                          reason newReason: String = "discontinuity", clearInput: Bool = false,
                                          onlyOnSignalChange: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active && epoch == value else { return false }
        guard !onlyOnSignalChange || newSignal != signal else { return false }
        revision &+= 1
        if let newSignal { signal = newSignal }
        if let source { signalSource = source }
        reason = newReason; inputConfirmed = false
        if clearInput { videoInput = nil }
        return true
    }
    @discardableResult func setVideoInput(_ input: VideoInputParameters, epoch value: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active && epoch == value else { oldEpochRejected += 1; return false }
        guard videoInput != input else { return false }
        revision &+= 1; videoInput = input; inputConfirmed = false; reason = "video-parameter-change"
        return true
    }
    func confirmInput(_ token: Token) {
        lock.lock(); defer { lock.unlock() }
        if active && epoch == token.epoch && revision == token.revision { inputConfirmed = true }
    }
    // A single queued task reconciles the latest complete snapshot, never a stale event closure.
    func scheduleRecovery(_ value: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active && epoch == value, !recoveryScheduled else { return false }
        recoveryScheduled = true; return true
    }
    func drainRecovery(_ value: UInt64) { lock.lock(); defer { lock.unlock() }; if epoch == value { recoveryScheduled = false } }
    func recoverySnapshot() -> (revision: UInt64, signal: Bool?, input: VideoInputParameters?, confirmed: Bool, source: String, reason: String, oldEpochRejected: Int) {
        lock.lock(); defer { lock.unlock() }
        return (revision, signal, videoInput, inputConfirmed, signalSource, reason, oldEpochRejected)
    }
    func snapshot() -> (epoch: UInt64, revision: UInt64, active: Bool, signal: Bool?, received: Int, rejected: Int, packets: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (epoch, revision, active, signal, received, rejected, highPackets, highBytes)
    }
    func reserve(bytes size: Int, epoch value: UInt64) -> Token? {
        lock.lock(); defer { lock.unlock() }
        guard active && epoch == value else { oldEpochRejected += 1; return nil }
        received += 1
        guard size > 0, size <= StreamLimits.packetBytes,
              leases.count < StreamLimits.queuedPackets, size <= StreamLimits.queuedBytes - bytes else {
            rejected += 1; revision &+= 1; inputConfirmed = false; reason = "encoded-admission-overflow"; return nil
        }
        serial &+= 1; leases[serial] = size; bytes += size
        highPackets = max(highPackets, leases.count); highBytes = max(highBytes, bytes)
        return Token(epoch: epoch, revision: revision, id: serial)
    }
    func release(_ token: Token) {
        lock.lock(); defer { lock.unlock() }
        guard epoch == token.epoch, let size = leases.removeValue(forKey: token.id) else { return }
        bytes -= size
    }
    func accepts(_ token: Token) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if epoch != token.epoch { oldEpochRejected += 1 }
        return active && epoch == token.epoch && revision == token.revision
    }
    func acceptsForDisplay(_ token: Token) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if epoch != token.epoch { oldEpochRejected += 1 }
        return active && epoch == token.epoch && revision == token.revision && inputConfirmed && signal != false
    }
}

func matchesVideoGeometry(codedWidth: Int, codedHeight: Int, presentationWidth: Double, presentationHeight: Double, sdkWidth: Int, sdkHeight: Int) -> Bool {
    // H.264 coded dimensions can include macroblock padding removed by clean aperture.
    (1...4112).contains(codedWidth) && (1...2176).contains(codedHeight)
        && (1...4096).contains(sdkWidth) && (1...2160).contains(sdkHeight)
        && presentationWidth == Double(sdkWidth) && presentationHeight == Double(sdkHeight)
        && presentationWidth <= Double(codedWidth) && presentationHeight <= Double(codedHeight)
}

enum StreamError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let text): return text } }
}

struct AnnexNAL {
    let bytes: Data
    let stamp: MediaStamp
}

// Streaming Annex-B only: a NAL ends at the next start code, never at callback end.
struct AnnexBParser {
    private var bytes: [UInt8] = []
    private var stamps: [(offset: Int, stamp: MediaStamp)] = []
    mutating func feed(_ input: Data, stamp: MediaStamp) throws -> [AnnexNAL] {
        do { return try append(input, stamp: stamp) }
        catch { self = AnnexBParser(); throw error }
    }
    private mutating func append(_ input: Data, stamp: MediaStamp) throws -> [AnnexNAL] {
        guard !input.isEmpty, input.count <= StreamLimits.packetBytes,
              bytes.count + input.count <= StreamLimits.packetBytes * 2, stamps.count < 4096 else {
            throw StreamError.invalid("empty/oversized input or incomplete NAL exceeds limit")
        }
        stamps.append((bytes.count, stamp)); bytes.append(contentsOf: input)
        var codes: [(Int, Int)] = []
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0 && bytes[i+1] == 0 {
                if bytes[i+2] == 1 { codes.append((i, 3)); i += 3; continue }
                if i + 3 < bytes.count && bytes[i+2] == 0 && bytes[i+3] == 1 {
                    codes.append((i, 4)); i += 4; continue
                }
            }
            i += 1
        }
        guard let first = codes.first else {
            guard bytes.count <= 3, bytes.allSatisfy({ $0 == 0 }) else {
                throw StreamError.invalid("unsupported framing: expected Annex-B start code; callback boundary is not a frame")
            }
            return []
        }
        guard bytes[..<first.0].allSatisfy({ $0 == 0 }) else { throw StreamError.invalid("bytes before Annex-B prefix") }
        var result: [AnnexNAL] = []
        for n in 0..<max(0, codes.count - 1) {
            let begin = codes[n].0 + codes[n].1
            var end = codes[n+1].0
            while end > begin && bytes[end-1] == 0 { end -= 1 }
            guard end > begin, end - begin <= StreamLimits.packetBytes else { throw StreamError.invalid("empty/oversized NAL") }
            let origin = stamps.last(where: { $0.offset <= begin })?.stamp ?? stamp
            result.append(AnnexNAL(bytes: Data(bytes[begin..<end]), stamp: origin))
        }
        let keep = codes.last!.0
        let origin = stamps.last(where: { $0.offset <= keep })?.stamp ?? stamp
        bytes = Array(bytes[keep...])
        stamps = [(0, origin)] + stamps.filter { $0.offset > keep }.map { ($0.offset - keep, $0.stamp) }
        guard bytes.count <= StreamLimits.packetBytes + 4 else { throw StreamError.invalid("incomplete NAL exceeds limit") }
        return result
    }
}

struct H264AccessUnit {
    let nals: [Data]
    let sps: Data
    let pps: Data
    let randomAccess: Bool
    let stamp: MediaStamp
    var lengthPrefixed: Data {
        var result = Data()
        for nal in nals {
            var size = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
            result.append(nal)
        }
        return result
    }
}

// Only the syntax needed by our supported progressive 8-bit 4:2:0 AVC path.
// ITU-T H.264 (08/2024) 7.3.2/7.3.3 and new-picture tests in 7.4.1.2.4.
private struct H264Bits {
    private let bytes: [UInt8]
    private var position = 0
    init(_ nal: Data) throws {
        guard nal.count >= 2, nal.count <= StreamLimits.packetBytes else { throw StreamError.invalid("truncated/oversized H264 RBSP") }
        let input = Array(nal.dropFirst())
        var output: [UInt8] = [], zeros = 0, i = 0
        output.reserveCapacity(input.count)
        while i < input.count {
            let byte = input[i]
            if zeros >= 2 {
                if byte == 3 {
                    guard i + 1 < input.count, input[i+1] <= 3 else { throw StreamError.invalid("invalid emulation-prevention sequence") }
                    zeros = 0; i += 1; continue
                }
                guard byte > 2 else { throw StreamError.invalid("unescaped H264 RBSP byte sequence") }
            }
            output.append(byte); zeros = byte == 0 ? zeros + 1 : 0; i += 1
        }
        bytes = output
    }
    mutating func fixed(_ count: Int) throws -> Int {
        guard (0...32).contains(count), count <= bytes.count * 8 - position else { throw StreamError.invalid("truncated H264 syntax") }
        var value = 0
        for _ in 0..<count {
            value = (value << 1) | Int((bytes[position / 8] >> (7 - position % 8)) & 1)
            position += 1
        }
        return value
    }
    mutating func bit() throws -> Bool { try fixed(1) != 0 }
    mutating func ue(_ maximum: Int = 16_777_215) throws -> Int {
        var zeros = 0
        while try !bit() {
            zeros += 1
            guard zeros <= 30 else { throw StreamError.invalid("Exp-Golomb prefix exceeds limit") }
        }
        let value = (1 << zeros) - 1 + (try fixed(zeros))
        guard value <= maximum else { throw StreamError.invalid("Exp-Golomb value exceeds supported range") }
        return value
    }
    mutating func se(_ maximum: Int = 65_535) throws -> Int {
        let value = try ue(maximum * 2)
        return value & 1 == 0 ? -(value / 2) : (value + 1) / 2
    }
    var moreRBSP: Bool {
        guard position < bytes.count * 8 else { return false }
        if (bytes[position / 8] >> (7 - position % 8)) & 1 == 0 { return true }
        for bit in (position + 1)..<(bytes.count * 8) {
            if (bytes[bit / 8] >> (7 - bit % 8)) & 1 != 0 { return true }
        }
        return false
    }
    mutating func finish() throws {
        guard try bit(), bytes.count * 8 - position < 8 else { throw StreamError.invalid("invalid RBSP trailing bits") }
        while position < bytes.count * 8 {
            guard try !bit() else { throw StreamError.invalid("invalid RBSP padding") }
        }
    }
    mutating func hrd() throws {
        let count = try ue(31)
        _ = try fixed(8)
        for _ in 0...count { _ = try ue(); _ = try ue(); _ = try bit() }
        _ = try fixed(20)
    }
    mutating func vui() throws {
        if try bit() {
            let aspect = try fixed(8)
            guard aspect <= 16 || aspect == 255 else { throw StreamError.invalid("unsupported aspect_ratio_idc") }
            if aspect == 255 {
                guard try fixed(16) > 0, try fixed(16) > 0 else { throw StreamError.invalid("invalid SAR") }
            }
        }
        if try bit() { _ = try bit() }
        if try bit() { _ = try fixed(4); if try bit() { _ = try fixed(24) } }
        if try bit() { _ = try ue(5); _ = try ue(5) }
        if try bit() {
            guard try fixed(32) > 0, try fixed(32) > 0 else { throw StreamError.invalid("invalid VUI timing") }
            _ = try bit()
        }
        let nalHRD = try bit(); if nalHRD { try hrd() }
        let vclHRD = try bit(); if vclHRD { try hrd() }
        if nalHRD || vclHRD { _ = try bit() }
        _ = try bit()
        if try bit() {
            _ = try bit(); _ = try ue(16); _ = try ue(16); _ = try ue(16); _ = try ue(16)
            _ = try ue(16); _ = try ue(16)
        }
    }
}

private struct H264Sequence {
    let raw: Data
    let id: Int
    let frameBits: Int
    let pocType: Int
    let pocBits: Int
    let macroblocks: Int
    init(_ raw: Data) throws {
        var b = try H264Bits(raw)
        let profile = try b.fixed(8), constraints = try b.fixed(8)
        _ = try b.fixed(8) // level_idc is retained in raw SPS and validated by CoreMedia/VT.
        guard [66, 77, 100].contains(profile), constraints & 3 == 0 else { throw StreamError.invalid("unsupported H264 profile/reserved constraint bits") }
        id = try b.ue(31)
        if profile == 100 {
            guard try b.ue(3) == 1, try b.ue(6) == 0, try b.ue(6) == 0 else { throw StreamError.invalid("only 8-bit 4:2:0 H264 is supported") }
            _ = try b.bit()
            guard try !b.bit() else { throw StreamError.invalid("SPS scaling matrices are unsupported") }
        }
        frameBits = try b.ue(12) + 4
        pocType = try b.ue(2)
        guard pocType != 1 else { throw StreamError.invalid("POC type 1 is unsupported; require type 0 or 2") }
        pocBits = pocType == 0 ? try b.ue(12) + 4 : 0
        _ = try b.ue(16); _ = try b.bit()
        let width = try b.ue(256) + 1, height = try b.ue(135) + 1
        guard try b.bit() else { throw StreamError.invalid("interlaced/MBAFF SPS is unsupported") }
        _ = try b.bit()
        if try b.bit() {
            let left = try b.ue(8192), right = try b.ue(8192), top = try b.ue(8192), bottom = try b.ue(8192)
            guard (left + right) * 2 < width * 16, (top + bottom) * 2 < height * 16 else { throw StreamError.invalid("SPS cropping exceeds coded picture") }
        }
        if try b.bit() { try b.vui() }
        try b.finish()
        macroblocks = width * height; self.raw = raw
    }
}

private struct H264PictureParameters {
    let raw: Data
    let id: Int
    let sequenceID: Int
    let bottomPOCPresent: Bool
    init(_ raw: Data, sequences: [Int: H264Sequence]) throws {
        var b = try H264Bits(raw)
        id = try b.ue(255); sequenceID = try b.ue(31)
        guard sequences[sequenceID] != nil else { throw StreamError.invalid("PPS references unknown SPS") }
        _ = try b.bit(); bottomPOCPresent = try b.bit()
        guard try b.ue(7) == 0 else { throw StreamError.invalid("FMO/slice groups are unsupported") }
        _ = try b.ue(31); _ = try b.ue(31); _ = try b.bit()
        guard try b.fixed(2) <= 2 else { throw StreamError.invalid("invalid weighted_bipred_idc") }
        let qp = try b.se(26), qs = try b.se(26)
        guard (-26...25).contains(qp), (-26...25).contains(qs) else { throw StreamError.invalid("invalid PPS QP") }
        _ = try b.se(12); _ = try b.bit(); _ = try b.bit()
        guard try !b.bit() else { throw StreamError.invalid("redundant pictures are unsupported") }
        if b.moreRBSP {
            _ = try b.bit() // transform_8x8_mode_flag
            guard try !b.bit() else { throw StreamError.invalid("PPS scaling matrices are unsupported") }
            _ = try b.se(12)
        }
        try b.finish(); self.raw = raw
    }
}

private struct H264PictureIdentity: Equatable {
    let frame: Int
    let pps: Int
    let reference: Bool // Only zero versus nonzero matters, not differences between 1/2/3.
    let idr: Bool
    let idrID: Int?
    let poc: Int?
    let deltaBottom: Int?
}

// Restricted to ordered primary slices. No AUD/PTS/first_mb-only frame assumptions.
struct H264Assembler {
    private(set) var sps: Data?
    private(set) var pps: Data?
    private(set) var sawAUD = false
    private(set) var boundaryDescription = "Annex-B/H264-picture-boundary"
    private var sequences: [Int: H264Sequence] = [:]
    private var pictures: [Int: H264PictureParameters] = [:]
    private var nals: [Data] = []
    private var size = 0
    private var stamp: MediaStamp?
    private var picture: H264PictureIdentity?
    private var pictureSPS: Data?
    private var picturePPS: Data?
    private var lastMB = -1
    private var needsIDR = true

    mutating func consume(_ nal: AnnexNAL) throws -> H264AccessUnit? {
        do { return try accept(nal) }
        catch { self = H264Assembler(); throw error }
    }
    private mutating func clearPicture() {
        nals.removeAll(); size = 0; stamp = nil; picture = nil; pictureSPS = nil; picturePPS = nil; lastMB = -1
    }
    private mutating func finishPicture() -> H264AccessUnit? {
        defer { clearPicture() }
        guard let picture, let pictureSPS, let picturePPS, let stamp, picture.idr || !needsIDR else { return nil }
        needsIDR = false
        return H264AccessUnit(nals: nals, sps: pictureSPS, pps: picturePPS, randomAccess: picture.idr, stamp: stamp)
    }
    private mutating func append(_ bytes: Data) throws {
        guard nals.count < 256, bytes.count <= StreamLimits.accessUnitBytes - size - 4 else { throw StreamError.invalid("access unit exceeds byte/NAL limit") }
        nals.append(bytes); size += bytes.count + 4
    }
    private mutating func accept(_ nal: AnnexNAL) throws -> H264AccessUnit? {
        guard let header = nal.bytes.first, header & 0x80 == 0, nal.bytes.count <= StreamLimits.packetBytes else { throw StreamError.invalid("invalid/oversized H264 NAL header") }
        let type = header & 0x1f, reference = header & 0x60 != 0
        guard [1, 5, 6, 7, 8, 9, 10, 11, 12].contains(type) else { throw StreamError.invalid("unsupported H264 NAL type \(type)") }
        guard (![5,7,8].contains(type) || reference) && (![6,9,10,11,12].contains(type) || !reference) else { throw StreamError.invalid("invalid nal_ref_idc for NAL type") }
        if type == 7 || type == 8 {
            guard nal.bytes.count <= StreamLimits.parameterBytes else { throw StreamError.invalid("parameter set exceeds size limit") }
            var changed = false
            if type == 7 {
                let value = try H264Sequence(nal.bytes)
                changed = sequences[value.id]?.raw != nal.bytes
                sequences[value.id] = value; sps = nal.bytes
            } else {
                let value = try H264PictureParameters(nal.bytes, sequences: sequences)
                changed = pictures[value.id]?.raw != nal.bytes
                pictures[value.id] = value; pps = nal.bytes
            }
            guard sequences.count <= 32, pictures.count <= 64,
                  sequences.values.reduce(0, { $0 + $1.raw.count }) + pictures.values.reduce(0, { $0 + $1.raw.count }) <= 262_144 else {
                throw StreamError.invalid("parameter-set cache exceeds limit")
            }
            // SPS/PPS following VCL starts the next access unit even when unchanged.
            let completed = picture == nil ? nil : finishPicture()
            if changed { needsIDR = true }
            boundaryDescription = "Annex-B/H264-picture-boundary"
            return completed
        }
        if type == 9 {
            var b = try H264Bits(nal.bytes); _ = try b.fixed(3); try b.finish()
            sawAUD = true; boundaryDescription = "Annex-B/AUD"
            return finishPicture()
        }
        if type == 10 || type == 11 {
            var b = try H264Bits(nal.bytes); try b.finish()
            let completed = finishPicture(); needsIDR = true
            return completed
        }
        if type == 6 || type == 12 {
            _ = try H264Bits(nal.bytes)
            let completed = type == 6 && picture != nil ? finishPicture() : nil
            if completed != nil { boundaryDescription = "Annex-B/H264-picture-boundary" }
            try append(nal.bytes)
            return completed
        }
        var b = try H264Bits(nal.bytes)
        let firstMB = try b.ue(65_535), sliceType = try b.ue(9) % 5, ppsID = try b.ue(255)
        guard sliceType <= 2, type != 5 || sliceType == 2 else { throw StreamError.invalid("unsupported SP/SI or non-I IDR slice") }
        // Joining mid-GOP can deliver dependent slices before the next parameter sets and IDR.
        if type == 1 && needsIDR && picture == nil {
            clearPicture()
            return nil
        }
        guard let parameters = pictures[ppsID], let sequence = sequences[parameters.sequenceID] else { throw StreamError.invalid("slice references unknown PPS/SPS") }
        guard firstMB < sequence.macroblocks else { throw StreamError.invalid("slice first_mb outside SPS picture") }
        let frame = try b.fixed(sequence.frameBits)
        guard type != 5 || frame == 0 else { throw StreamError.invalid("IDR frame_num must be zero") }
        let idrID = type == 5 ? try b.ue(65_535) : nil
        let poc = sequence.pocType == 0 ? try b.fixed(sequence.pocBits) : nil
        let deltaBottom = sequence.pocType == 0 && parameters.bottomPOCPresent ? try b.se() : nil
        let identity = H264PictureIdentity(frame: frame, pps: ppsID, reference: reference, idr: type == 5, idrID: idrID, poc: poc, deltaBottom: deltaBottom)
        var completed: H264AccessUnit?
        if picture != identity {
            guard firstMB == 0 else { throw StreamError.invalid("new picture lacks first ordered slice; ASO/missing slice unsupported") }
            if picture != nil {
                completed = finishPicture(); boundaryDescription = "Annex-B/H264-picture-boundary"
            }
            picture = identity; stamp = nal.stamp; pictureSPS = sequence.raw; picturePPS = parameters.raw
            sps = sequence.raw; pps = parameters.raw
        } else {
            guard firstMB > lastMB else { throw StreamError.invalid("unordered/duplicate slice; ASO/redundancy unsupported") }
        }
        lastMB = firstMB
        try append(nal.bytes)
        return completed
    }
}

#if CORE_CHECKS
enum TracerLogCheck {
    static func validate(_ data: Data) throws {
        guard !data.isEmpty, data.count <= StreamLimits.logBytes else { throw StreamError.invalid("empty or oversized tracer log") }
        var session: String?, epoch: UInt64?, previousTime = -Double.infinity
        var started = false, ended = false, format = false, signal = false
        var previousDecoded: UInt64 = 0, previousDisplayed: UInt64 = 0
        var previousJobs: UInt64 = 0, previousCompleted: UInt64 = 0
        var progressing = false, liveRows = 0
        for line in data.split(separator: 10) {
            guard !ended, let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = row["session"] as? String, !id.isEmpty,
                  let value = row["epoch"] as? UInt64, let time = row["monotonic"] as? Double,
                  time.isFinite, time >= previousTime, let event = row["event"] as? String,
                  row["schema"] as? Int == 1 else { throw StreamError.invalid("invalid row/schema/session/epoch/monotonic or rows after end") }
            if session == nil { session = id; epoch = value }
            guard session == id, epoch == value else { throw StreamError.invalid("mixed sessions or epochs") }
            previousTime = time
            if !started {
                guard event == "start" else { throw StreamError.invalid("missing start") }
                started = true; continue
            }
            switch event {
            case "start": throw StreamError.invalid("duplicate start")
            case "decoder-format":
                let width = row["width"] as? Int ?? 0, height = row["height"] as? Int ?? 0
                format = row["source"] as? String == "H264-SPS/CoreMedia" && ["Annex-B/AUD", "Annex-B/H264-picture-boundary"].contains(row["framing"] as? String ?? "") && row["codec"] as? String == "H264" && (1...4096).contains(width) && (1...2160).contains(height)
            case "signal":
                signal = row["valid"] as? Bool == true && ["SDK-input-recovered", "operator-confirmed-moving-Nikon"].contains(row["source"] as? String ?? "")
            case "stats":
                guard let decoded = row["decoded"] as? UInt64, let displayed = row["displayed"] as? UInt64,
                      decoded >= previousDecoded, displayed >= previousDisplayed, displayed <= decoded,
                      let received = row["received"] as? Int, received >= 0,
                      let packets = row["highPackets"] as? Int, (0...StreamLimits.queuedPackets).contains(packets),
                      let bytes = row["highBytes"] as? Int, (0...StreamLimits.queuedBytes).contains(bytes) else { throw StreamError.invalid("invalid or decreasing statistics/capacity") }
                let gpu = (row["displaySource"] as? String)?.hasPrefix("gpu-command-completed;") == true
                if gpu {
                    guard let jobs = row["renderJobsSubmitted"] as? UInt64, jobs >= previousJobs,
                          let completed = row["renderJobsCompleted"] as? UInt64, completed >= previousCompleted, completed <= jobs,
                          let sources = row["uniqueSourcesSubmitted"] as? UInt64, displayed <= sources, sources <= decoded, sources <= jobs,
                          displayed <= completed,
                          let high = row["renderHighWater"] as? Int, (0...2).contains(high),
                          row["parameterVersion"] as? UInt64 != nil,
                          row["renderReplaced"] as? UInt64 != nil,
                          let gpuSeconds = row["gpuDurationSeconds"] as? Double, gpuSeconds.isFinite, gpuSeconds >= 0 else { throw StreamError.invalid("invalid GPU jobs/source/capacity/version evidence") }
                    previousJobs = jobs; previousCompleted = completed
                }
                if row["live"] as? Bool == true {
                    guard signal, format, row["signalValid"] as? Bool == true,
                          let input = row["input"] as? [String: Any], input["source"] as? String == "BCVideoParam",
                          let width = input["width"] as? Int, (1...4096).contains(width),
                          let height = input["height"] as? Int, (1...2160).contains(height),
                          let fps = input["fps"] as? Int, fps > 0, let show = input["showFPS"] as? String, !show.isEmpty,
                          input["codecRaw"] as? Int == 96,
                          let rx = row["receivedMonotonic"] as? Double, let done = row["decodedMonotonic"] as? Double,
                          let shown = row["enqueuedMonotonic"] as? Double, rx <= done, done <= shown, shown <= time,
                          let frame = row["frameID"] as? UInt64, frame > 0,
                          let raw = row["rawPTS"] as? String, UInt64(raw) != nil,
                          row["ptsUnit"] as? String == "unknown", displayed > 0 else { throw StreamError.invalid("live row lacks signal/format/timing/actual specs evidence") }
                    if gpu {
                        guard let submitted = row["submittedMonotonic"] as? Double, let completed = row["completedMonotonic"] as? Double,
                              submitted.isFinite, completed.isFinite, done <= submitted, submitted <= completed, completed == shown,
                              row["frameEpoch"] as? UInt64 == value, row["frameRevision"] as? UInt64 == row["revision"] as? UInt64,
                              row["currentParameterVersion"] as? UInt64 == row["parameterVersion"] as? UInt64,
                              time-rx < 2, time-completed < 2 else { throw StreamError.invalid("live GPU row lacks fresh submitted/completed evidence") }
                    }
                    if liveRows > 0 && decoded > previousDecoded && displayed > previousDisplayed { progressing = true }
                    liveRows += 1
                }
                previousDecoded = decoded; previousDisplayed = displayed
            case "end":
                guard let reason = row["reason"] as? String, !reason.isEmpty else { throw StreamError.invalid("missing end reason") }
                ended = true
            default: break
            }
        }
        guard started && ended && progressing && liveRows >= 2 else { throw StreamError.invalid("missing end or continuous live decode/display evidence; hardware still pending") }
    }
}

private struct HeaderBits {
    var bits: [Bool] = []
    mutating func bit(_ value: Bool) { bits.append(value) }
    mutating func fixed(_ value: Int, _ count: Int) {
        for shift in (0..<count).reversed() { bit((value >> shift) & 1 != 0) }
    }
    mutating func ue(_ value: Int) {
        let code = value + 1, length = Int.bitWidth - code.leadingZeroBitCount
        for _ in 1..<length { bit(false) }; fixed(code, length)
    }
    mutating func se(_ value: Int) { ue(value <= 0 ? -value * 2 : value * 2 - 1) }
    mutating func nal(_ header: UInt8) -> [UInt8] {
        bit(true); while bits.count % 8 != 0 { bit(false) }
        var bytes: [UInt8] = [header], zeros = 0
        for offset in stride(from: 0, to: bits.count, by: 8) {
            let byte = bits[offset..<offset+8].reduce(UInt8(0)) { ($0 << 1) | ($1 ? 1 : 0) }
            if zeros >= 2 && byte <= 3 { bytes.append(3); zeros = 0 }
            bytes.append(byte); zeros = byte == 0 ? zeros + 1 : 0
        }
        return bytes
    }
}

@main enum CoreChecks {
    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        guard condition() else {
            print("not ok 1 - \(name)\n# tests 1\n# pass 0\n# fail 1")
            exit(1)
        }
    }
    static func main() throws {
        if CommandLine.arguments.count > 1 {
            guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--tracer-log" else {
                fputs("Usage: check-core [--tracer-log PATH]\n", stderr); exit(2)
            }
            do {
                let url = URL(fileURLWithPath: CommandLine.arguments[2])
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0 && size <= StreamLimits.logBytes else { throw StreamError.invalid("missing/empty/oversized log") }
                try TracerLogCheck.validate(Data(contentsOf: url))
                print("Tracer log internally consistent; physical witness and signed installs remain required")
            } catch { fputs("Tracer FAIL: \(error)\n", stderr); exit(1) }
            return
        }
        let audioParameters = CameraAudioParameters(codec: 37, sampleRate: 48000, channels: 2, channelBits: 16, samplesPerPacket: 1024)
        check(audioParameters.supportsADTS, "valid SDK AAC parameters permit live ADTS decoding")
        let adts = Data([0xff,0xf1,0x4c,0x80,0x01,0x3f,0xfc,0x11,0x22]) // AAC-LC, 48 kHz stereo, 9 bytes.
        for cut in 0...adts.count {
            var framing = ADTSFramer()
            let first = try framing.feed(Data(adts.prefix(cut)), parameters: audioParameters)
            let second = try framing.feed(Data(adts.dropFirst(cut)), parameters: audioParameters)
            check(first + second == [adts], "ADTS survives every callback split")
        }
        var partialAudio = ADTSFramer()
        check(try! partialAudio.feed(Data(adts.prefix(8)), parameters: audioParameters).isEmpty, "incomplete ADTS never reaches the decoder")
        var oversizedAudio = ADTSFramer()
        do {
            _ = try oversizedAudio.feed(Data(repeating: 0, count: ADTSFramer.maximumInputBytes + 1), parameters: audioParameters)
            check(false, "oversized audio callback is rejected")
        } catch {}
        for index in [0,1,2,3,4] {
            var bad = adts; bad[index] = 0
            var framing = ADTSFramer()
            do { _ = try framing.feed(bad, parameters: audioParameters); check(false, "corrupt/mismatched ADTS is rejected") } catch {}
        }
        let stamp = MediaStamp(rawPTS: UInt64.max, flipped: true, received: 1)
        var parser = AnnexBParser()
        let nals = try parser.feed(Data([0,0,0,1,0x67,0x64,0,0x1f,0,0,1,0x68,0x80,0,0,1]), stamp: stamp)
        check(nals.count == 2, "Annex-B splits multiple NALs without assuming callback equals frame")
        let stream = Data([0,0,0,1,0x67,0x64,0,0x1f,0,0,1,0x68,0x80,0,0,1])
        for cut in 1..<stream.count {
            var split = AnnexBParser()
            let a = try split.feed(stream.prefix(cut), stamp: stamp)
            let b = try split.feed(stream.suffix(stream.count-cut), stamp: stamp)
            check((a+b).map(\.bytes) == nals.map(\.bytes), "start codes and NAL payload survive every cross-batch cut")
        }
        for bad in [Data(), Data([4,0,0,0,0x65]), Data([0,0,1,0,0,1]), Data(repeating: 0, count: StreamLimits.packetBytes+1)] {
            var broken = AnnexBParser()
            do { _ = try broken.feed(bad, stamp: stamp); check(false, "bad framing must fail") }
            catch { check(try! broken.feed(stream, stamp: stamp).count == 2, "parser resets after rejected input") }
        }
        var short = AnnexBParser()
        check(try! short.feed(Data([0,0]), stamp: stamp).isEmpty, "partial prefix waits without guessing")
        let mutable = NSMutableData(data: Data([1,2,3]))
        let copy = Data(bytes: mutable.bytes, count: mutable.length)
        mutable.resetBytes(in: NSRange(location: 0, length: 3))
        check(copy == Data([1,2,3]), "copied SDK storage survives caller mutation")
        let gate = StreamAdmission(), epoch = gate.start()
        let videoInput = VideoInputParameters(width: 1920, height: 1080, fps: 60, decimal: false, showFPS: "60", codec: 96)
        gate.setVideoInput(videoInput, epoch: epoch)
        check(gate.recoverySnapshot().input == videoInput && gate.scheduleRecovery(epoch) && !gate.scheduleRecovery(epoch), "critical recovery coalesces without losing latest parameters")
        gate.discontinuity(epoch, signal: false, source: "SDK-input-lost")
        check(!gate.recoverySnapshot().confirmed && gate.recoverySnapshot().input == videoInput, "signal loss invalidates active format but retains checked SDK expectations")
        gate.drainRecovery(epoch)
        var permits: [StreamAdmission.Token] = []
        for _ in 0..<StreamLimits.queuedPackets { permits.append(gate.reserve(bytes: 1, epoch: epoch)!) }
        check(gate.reserve(bytes: 1, epoch: epoch) == nil, "capacity checked before dispatch")
        check(!gate.accepts(permits[0]), "overflow invalidates dependent encoded frames")
        for p in permits { gate.release(p); gate.release(p) }
        var large: [StreamAdmission.Token] = []
        for _ in 0..<8 { large.append(gate.reserve(bytes: StreamLimits.packetBytes, epoch: epoch)!) }
        check(gate.reserve(bytes: 1, epoch: epoch) == nil, "byte capacity enforced independently of count")
        for p in large { gate.release(p) }
        check(gate.reserve(bytes: 0, epoch: epoch) == nil, "empty media rejected")
        let token = gate.reserve(bytes: 1, epoch: epoch)!
        check(gate.accepts(token) && !gate.acceptsForDisplay(token), "unvalidated input cannot display")
        gate.discontinuity(epoch, signal: true)
        check(!gate.accepts(token), "signal transition invalidates previous queued media")
        let current = gate.reserve(bytes: 1, epoch: epoch)!
        gate.confirmInput(current)
        check(gate.acceptsForDisplay(current), "current verified input can display")
        gate.stop(); check(!gate.accepts(current), "explicit stop invalidates without disconnect callback")
        let next = gate.start(); check(next != epoch && !gate.accepts(current), "new epoch cannot publish old decode")
        check(gate.recoverySnapshot().oldEpochRejected > 0, "old decode rejection is counted for recovery evidence")
        check(gate.recoverySnapshot().input == nil, "new session never inherits old input format")
        gate.setVideoInput(videoInput, epoch: epoch)
        check(gate.recoverySnapshot().input == nil, "old parameter callback cannot restore current input")
        let recoveryGate = StreamAdmission(), recoveryEpoch = recoveryGate.start()
        recoveryGate.setVideoInput(videoInput, epoch: recoveryEpoch)
        let recoveryToken = recoveryGate.reserve(bytes: 1, epoch: recoveryEpoch)!
        recoveryGate.confirmInput(recoveryToken)
        check(recoveryGate.recoverySnapshot().confirmed, "only current verified decoder format confirms input")
        check(recoveryGate.acceptsForDisplay(recoveryToken) && recoveryGate.snapshot().signal == nil,
              "verified input does not require a recovery event or change SDK signal state")
        check(!recoveryGate.setVideoInput(videoInput, epoch: recoveryEpoch) && recoveryGate.acceptsForDisplay(recoveryToken),
              "duplicate SDK parameters preserve the active decoder")
        recoveryGate.discontinuity(recoveryEpoch, signal: true, source: "SDK-input-recovered")
        recoveryGate.confirmInput(recoveryToken)
        check(!recoveryGate.recoverySnapshot().confirmed && !recoveryGate.accepts(recoveryToken), "recovery signal and old SPS cannot confirm live input")
        let resumed = recoveryGate.reserve(bytes: 1, epoch: recoveryEpoch)!
        recoveryGate.confirmInput(resumed)
        check(!recoveryGate.discontinuity(recoveryEpoch, signal: true, onlyOnSignalChange: true)
                && recoveryGate.acceptsForDisplay(resumed), "duplicate HDMI reports preserve the current frame")
        recoveryGate.release(resumed)
        recoveryGate.discontinuity(recoveryEpoch, signal: false, reason: "station-disconnect", clearInput: true)
        check(recoveryGate.recoverySnapshot().input == nil, "station disconnect clears old SDK parameter cache")
        recoveryGate.release(recoveryToken)
        gate.release(current)
        let fresh = gate.reserve(bytes: 1, epoch: next)!
        check(gate.accepts(fresh), "old release does not consume new capacity")
        check(!gate.acceptsForDisplay(current), "old epoch cannot display")
        gate.discontinuity(next, signal: false)
        let lost = gate.reserve(bytes: 1, epoch: next)!
        gate.confirmInput(lost)
        check(!gate.acceptsForDisplay(lost), "explicit SDK signal loss rejects even a verified format")
        check(matchesVideoGeometry(codedWidth: 1920, codedHeight: 1088, presentationWidth: 1920, presentationHeight: 1080, sdkWidth: 1920, sdkHeight: 1080), "clean aperture accepts macroblock-padded 1080 input")
        check(!matchesVideoGeometry(codedWidth: 1920, codedHeight: 1088, presentationWidth: 1920, presentationHeight: 1088, sdkWidth: 1920, sdkHeight: 1080), "actual presentation mismatch remains rejected")
        func nal(_ bytes: [UInt8]) -> AnnexNAL { AnnexNAL(bytes: Data(bytes), stamp: stamp) }
        func makeSPS(id: Int = 0, level: Int = 40, profile: Int = 100, pocType: Int = 0) -> [UInt8] {
            var b = HeaderBits()
            b.fixed(profile, 8); b.fixed(0, 8); b.fixed(level, 8); b.ue(id)
            if profile == 100 { b.ue(1); b.ue(0); b.ue(0); b.bit(false); b.bit(false) }
            b.ue(0); b.ue(pocType); if pocType == 0 { b.ue(0) }; b.ue(1); b.bit(false)
            b.ue(119); b.ue(67); b.bit(true); b.bit(true)
            b.bit(true); b.ue(0); b.ue(0); b.ue(0); b.ue(4); b.bit(false)
            return b.nal(0x67)
        }
        func makePPS(id: Int = 0, sps: Int = 0, groups: Int = 0) -> [UInt8] {
            var b = HeaderBits()
            b.ue(id); b.ue(sps); b.bit(true); b.bit(false); b.ue(groups)
            b.ue(0); b.ue(0); b.bit(false); b.fixed(0, 2)
            b.se(0); b.se(0); b.se(0); b.bit(true); b.bit(false); b.bit(false)
            return b.nal(0x68)
        }
        func makeSlice(frame: Int, poc: Int, first: Int = 0, idr: Bool = false, pps: Int = 0, idrID: Int = 0, reference: Bool = true, pocType: Int = 0) -> [UInt8] {
            var b = HeaderBits()
            b.ue(first); b.ue(idr ? 2 : 0); b.ue(pps); b.fixed(frame, 4)
            if idr { b.ue(idrID) }; if pocType == 0 { b.fixed(poc, 4) }
            return b.nal(idr ? 0x65 : reference ? 0x41 : 0x01)
        }
        var noAUD = H264Assembler()
        _ = try noAUD.consume(nal(makeSPS())); _ = try noAUD.consume(nal(makePPS()))
        _ = try noAUD.consume(nal(makeSlice(frame: 0, poc: 0, idr: true)))
        _ = try noAUD.consume(nal(makeSlice(frame: 0, poc: 0, first: 20, idr: true)))
        let withoutAUD = try noAUD.consume(nal(makeSlice(frame: 1, poc: 2)))
        check(withoutAUD?.nals.count == 2 && withoutAUD?.randomAccess == true, "no AUD picture identity completes one multi-slice frame")
        for profile in [66,77] {
            var common = H264Assembler()
            _ = try common.consume(nal(makeSPS(profile: profile))); _ = try common.consume(nal(makePPS()))
            _ = try common.consume(nal(makeSlice(frame: 0, poc: 0, idr: true)))
            check(try! common.consume(nal(makeSlice(frame: 1, poc: 2)))?.randomAccess == true, "progressive Main/Baseline parameter syntax supports no-AUD pictures")
        }
        var type2 = H264Assembler()
        _ = try type2.consume(nal(makeSPS(pocType: 2))); _ = try type2.consume(nal(makePPS()))
        _ = try type2.consume(nal(makeSlice(frame: 0, poc: 0, idr: true, pocType: 2)))
        check(try! type2.consume(nal(makeSlice(frame: 1, poc: 0, pocType: 2)))?.randomAccess == true, "POC type 2 uses normative frame identity without reading absent POC bits")
        var escaped = try H264Bits(Data([1,0,0,3,1,0x80]))
        check(try! escaped.fixed(24) == 1, "valid emulation prevention is removed before header bit parsing")
        var au = H264Assembler()
        let sps = nal(makeSPS()), pps = nal(makePPS()), aud = nal([9,0x10])
        let idr = nal(makeSlice(frame: 0, poc: 0, idr: true)), slice = nal(makeSlice(frame: 1, poc: 2))
        do { _ = try au.consume(idr); check(false, "missing SPS/PPS must reject VCL") } catch {}
        _ = try au.consume(sps); _ = try au.consume(pps)
        _ = try au.consume(aud)
        _ = try au.consume(idr); _ = try au.consume(nal(makeSlice(frame: 0, poc: 0, first: 20, idr: true)))
        let frame = try au.consume(aud)
        var midGOP = H264Assembler()
        _ = try midGOP.consume(sps)
        check(try! midGOP.consume(slice) == nil && midGOP.sps == sps.bytes,
              "joining mid-GOP skips dependent slices without dropping the pending parameter set")
        _ = try midGOP.consume(pps)
        _ = try midGOP.consume(idr)
        check(try! midGOP.consume(aud)?.randomAccess == true, "the next complete IDR starts monitoring")
        check(frame?.nals.count == 2 && frame?.randomAccess == true, "multiple slices form one complete AUD access unit")
        check(frame?.stamp == stamp, "raw PTS and rollover preserved without guessing units")
        check(frame?.lengthPrefixed.count == frame!.nals.reduce(0, { $0 + $1.count + 4 }) && frame?.lengthPrefixed.prefix(4) == Data([0,0,0,UInt8(idr.bytes.count)]), "owned NAL bytes get valid four-byte lengths")
        _ = try au.consume(idr)
        check(try! au.consume(nal([10,0x80]))?.randomAccess == true, "EOS completes preceding IDR")
        _ = try au.consume(slice)
        check(try! au.consume(aud) == nil, "EOS clears IDR identity and requires new random access")
        _ = try au.consume(idr); _ = try au.consume(aud)
        _ = try au.consume(nal(makeSPS(level: 41))); _ = try au.consume(slice)
        check(try! au.consume(aud) == nil, "changed SPS requires new IDR")
        do { _ = try au.consume(nal([0x82])); check(false, "forbidden header rejected") } catch {}
        do { _ = try au.consume(nal([32])); check(false, "HEVC/unsupported NAL is not treated as H264") } catch {}
        func prepared() throws -> H264Assembler {
            var value = H264Assembler(); _ = try value.consume(sps); _ = try value.consume(pps); return value
        }
        var pocBoundary = try prepared()
        _ = try pocBoundary.consume(idr)
        check(try! pocBoundary.consume(nal(makeSlice(frame: 0, poc: 2, idr: true))) != nil, "POC change identifies a new picture even with same frame_num")
        check(try! pocBoundary.consume(nal(makeSlice(frame: 0, poc: 2, idr: true, idrID: 1))) != nil, "idr_pic_id change identifies a new IDR picture")
        var repeated = try prepared()
        _ = try repeated.consume(idr)
        check(try! repeated.consume(sps) != nil, "SPS after VCL closes preceding picture")
        _ = try repeated.consume(pps); _ = try repeated.consume(slice)
        check(try! repeated.consume(aud)?.randomAccess == false, "identical parameter repetition does not reset IDR recovery")
        var prefix = try prepared()
        _ = try prefix.consume(idr)
        check(try! prefix.consume(nal([6,0x80]))?.randomAccess == true, "SEI following VCL closes previous AU")
        _ = try prefix.consume(slice)
        check(try! prefix.consume(aud)?.nals.first == Data([6,0x80]), "SEI belongs to following AU")
        var initialPrefix = H264Assembler()
        _ = try initialPrefix.consume(nal([6,0x80])); _ = try initialPrefix.consume(sps); _ = try initialPrefix.consume(pps)
        _ = try initialPrefix.consume(idr)
        check(try! initialPrefix.consume(aud)?.nals.first == Data([6,0x80]), "SEI before initial SPS/PPS survives into following IDR AU")
        var ref = try prepared()
        _ = try ref.consume(idr); _ = try ref.consume(slice)
        var secondRefSlice = makeSlice(frame: 1, poc: 2, first: 20); secondRefSlice[0] = 0x61
        check(try! ref.consume(nal(secondRefSlice)) == nil, "nonzero nal_ref_idc changes do not split same picture")
        check(try! ref.consume(nal(makeSlice(frame: 1, poc: 2, reference: false)))?.nals.count == 2, "zero/nonzero nal_ref_idc change splits picture")
        var ppsBoundary = try prepared()
        _ = try ppsBoundary.consume(nal(makePPS(id: 1))); _ = try ppsBoundary.consume(idr)
        check(try! ppsBoundary.consume(nal(makeSlice(frame: 0, poc: 0, idr: true, pps: 1))) != nil, "PPS id change splits picture")
        let badNALs = [makePPS(groups: 1), makePPS(sps: 1), makeSlice(frame: 0, poc: 0, idr: true, pps: 2), [0x67,0x64], [0x65,0,0,3], [0x65,0,0,3,4], [0x65,0,0,2], [0x65,0,0,0,0,0,0,0]]
        for bytes in badNALs {
            var invalid = try prepared()
            do { _ = try invalid.consume(nal(bytes)); check(false, "invalid/truncated/unsupported headers and unknown parameter ids rejected") } catch {}
        }
        var ordering = try prepared()
        _ = try ordering.consume(idr)
        do { _ = try ordering.consume(nal(makeSlice(frame: 1, poc: 2, first: 20))); check(false, "changed picture identity without first ordered slice is rejected") } catch {}
        var bounded = try prepared()
        for _ in 0..<256 { _ = try bounded.consume(nal([12,0x80])) }
        do { _ = try bounded.consume(nal([12,0x80])); check(false, "NAL count bound covers non-VCL prefix accumulation") } catch {}
        var byteBound = try prepared()
        let filler = Data([12]) + Data(repeating: 0xff, count: StreamLimits.packetBytes-1)
        for _ in 0..<3 { _ = try byteBound.consume(AnnexNAL(bytes: filler, stamp: stamp)) }
        do { _ = try byteBound.consume(AnnexNAL(bytes: filler, stamp: stamp)); check(false, "AU byte bound covers prefix accumulation") } catch {}
        for data in [Data(), Data("{}\n".utf8), Data("not json".utf8)] {
            do { try TracerLogCheck.validate(data); check(false, "absent tracer evidence must fail") } catch {}
        }
        // Small in-memory records only; never accepted as real hardware evidence.
        var rows: [[String: Any]] = [
            ["event": "start"],
            ["event": "signal", "valid": true, "source": "SDK-input-recovered"],
            ["event": "decoder-format", "source": "H264-SPS/CoreMedia", "framing": "Annex-B/AUD", "codec": "H264", "width": 1920, "height": 1080]
        ]
        for count in [1,2] {
            rows.append(["event": "stats", "received": count*3, "decoded": count, "displayed": count, "highPackets": 1, "highBytes": 100, "signalValid": true, "live": true,
                         "input": ["source": "BCVideoParam", "width": 1920, "height": 1080, "fps": 60, "showFPS": "60", "codecRaw": 96],
                         "receivedMonotonic": 0.1, "decodedMonotonic": 0.2, "enqueuedMonotonic": 0.3, "frameID": count, "rawPTS": "18446744073709551615", "ptsUnit": "unknown"])
        }
        rows.append(["event": "end", "reason": "operator-stop"])
        func encode(_ rows: [[String: Any]]) -> Data {
            var result = Data()
            for (i, values) in rows.enumerated() {
                var row = values
                row["schema"] = 1; row["session"] = row["session"] ?? "synthetic-unit-check"; row["epoch"] = 1; row["monotonic"] = Double(i + 1)
                result.append(try! JSONSerialization.data(withJSONObject: row)); result.append(10)
            }
            return result
        }
        try TracerLogCheck.validate(encode(rows))
        var gpuRows = rows
        // Parameter redraws are jobs, not new decoded/source frames; historical enqueue logs remain valid.
        for i in [3,4] {
            let count = UInt64(i-2)
            gpuRows[i]["displaySource"] = "gpu-command-completed; physical display requires witness"
            gpuRows[i]["renderJobsSubmitted"] = count*4; gpuRows[i]["renderJobsCompleted"] = count*3
            gpuRows[i]["uniqueSourcesSubmitted"] = count; gpuRows[i]["renderHighWater"] = 2
            gpuRows[i]["parameterVersion"] = count; gpuRows[i]["renderReplaced"] = count
            gpuRows[i]["currentParameterVersion"] = count; gpuRows[i]["frameEpoch"] = 1; gpuRows[i]["frameRevision"] = 1; gpuRows[i]["revision"] = 1
            gpuRows[i]["gpuDurationSeconds"] = 0.001
            gpuRows[i]["receivedMonotonic"] = Double(i); gpuRows[i]["decodedMonotonic"] = Double(i)+0.1
            gpuRows[i]["submittedMonotonic"] = Double(i)+0.2; gpuRows[i]["completedMonotonic"] = Double(i)+0.3
            gpuRows[i]["enqueuedMonotonic"] = Double(i)+0.3
        }
        try TracerLogCheck.validate(encode(gpuRows))
        for key in ["renderJobsCompleted", "uniqueSourcesSubmitted", "renderHighWater", "completedMonotonic", "parameterVersion"] {
            var broken = gpuRows; broken[4][key] = nil
            do { try TracerLogCheck.validate(encode(broken)); check(false, "GPU log requires explicit job/source/capacity/completion/version fields") } catch {}
        }
        var staleRedraw = gpuRows
        staleRedraw[4]["receivedMonotonic"] = 0.1
        do { try TracerLogCheck.validate(encode(staleRedraw)); check(false, "new GPU completion cannot keep an old source live") } catch {}
        var staleParameters = gpuRows; staleParameters[4]["currentParameterVersion"] = 9
        do { try TracerLogCheck.validate(encode(staleParameters)); check(false, "old parameter version cannot be live") } catch {}
        var invalids: [[[String: Any]]] = []
        var mixed = rows; mixed[4]["session"] = "another-session"; invalids.append(mixed)
        var decreased = rows; decreased[4]["decoded"] = 0; invalids.append(decreased)
        var noSignal = rows; noSignal[1]["valid"] = false; invalids.append(noSignal)
        var noSpecs = rows; noSpecs[4]["input"] = [:]; invalids.append(noSpecs)
        var noProgress = rows; noProgress[4]["decoded"] = 1; noProgress[4]["displayed"] = 1; invalids.append(noProgress)
        invalids.append(Array(rows.dropLast()))
        invalids.append(rows + [["event": "stats"]])
        for invalid in invalids {
            do { try TracerLogCheck.validate(encode(invalid)); check(false, "contradictory tracer evidence rejected") } catch {}
        }
        print("Core checks passed: framing, ownership, AU recovery, admission, epoch, timestamps, historical logs, ADTS audio, limits, recovery coalescing")
    }
}
#endif
