import CoreImage
import CoreVideo
import Metal
import Accelerate

private final class MonitorPlaneLease {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    deinit { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
}

enum MonitorImagePipeline {
    static let signalSpace = CGColorSpace(name: CGColorSpace.itur_709)!
    private static let nLogCubeDimension = 33
    private static let nLogFullCube = makeNLogViewAssistCube(videoRange: false)
    private static let nLogVideoCube = makeNLogViewAssistCube(videoRange: true)
    // Nikon N-Log Specification v1.0.0, pp. 3–4 (curve and BT.2020/D65 primaries):
    // https://download.nikonimglib.com/archive3/hDCmK00m9JDI03RPruD74xpoU905/N-Log_Specification_%28En%2901.pdf
    // This generated neutral view is independent of the bundled Nikon looks.
    fileprivate static func nLogReflectance(code: Double) -> Double {
        code < 452 ? pow(code/650, 3)-0.0075 : exp((code-619)/150)
    }
    fileprivate static func nLogViewRGB(_ rgb: [Double], videoRange: Bool) -> [Double] {
        let linear2020 = rgb.map { value in
            // Core Image already expands NV12 range. These scales reconstruct Nikon's nominal 10-bit code domain;
            // `.decoded` selects from the actual pixel format, while explicit video/full remain user overrides.
            let code = videoRange ? 64+min(1, max(0, value))*876 : min(1, max(0, value))*1023
            return nLogReflectance(code: code)
        }
        let linear709 = [
            1.660491*linear2020[0] - 0.587641*linear2020[1] - 0.072850*linear2020[2],
            -0.124550*linear2020[0] + 1.132900*linear2020[1] - 0.008349*linear2020[2],
            -0.018151*linear2020[0] - 0.100579*linear2020[1] + 1.118730*linear2020[2]
        ]
        return linear709.map { value in
            let positive = max(0, value)
            // Neutral, channel-independent SDR shoulder: 18% reflectance remains 18%, highlights approach one.
            let shoulder = positive/(positive+0.82)
            return min(1, max(0, shoulder < 0.018 ? 4.5*shoulder : 1.099*pow(shoulder, 0.45)-0.099))
        }
    }
    private static func makeNLogViewAssistCube(videoRange: Bool) -> CubeLUT {
        var rgba = Data(capacity: nLogCubeDimension*nLogCubeDimension*nLogCubeDimension*4*MemoryLayout<Float>.size)
        for b in 0..<nLogCubeDimension { for g in 0..<nLogCubeDimension { for r in 0..<nLogCubeDimension {
            let divisor = Double(nLogCubeDimension-1)
            let output = nLogViewRGB([Double(r)/divisor, Double(g)/divisor, Double(b)/divisor], videoRange: videoRange)
            for component in output+[1] {
                var value = Float(component); withUnsafeBytes(of: &value) { rgba.append(contentsOf: $0) }
            }
        } } }
        return CubeLUT(id: UUID(), title: videoRange ? "Built-in Nikon N-Log video-range view" : "Built-in Nikon N-Log full-range view",
                       dimension: nLogCubeDimension, rgba: rgba)
    }
    private static func applyCube(_ source: CIImage, lut: CubeLUT, failure: String) throws -> CIImage {
        guard let output = CIFilter(name: "CIColorCubeWithColorSpace", parameters: [kCIInputImageKey: source,
            "inputCubeDimension": lut.dimension, "inputCubeData": lut.rgba, "inputColorSpace": signalSpace])?.outputImage else {
            throw MonitorError.invalid(failure)
        }
        return output.cropped(to: source.extent)
    }
    static func applyLUT(_ source: CIImage, parameters p: MonitorParameters.Values, blendBase: CIImage? = nil) throws -> CIImage {
        let base = blendBase ?? source
        guard p.lutEnabled, p.canApplyLUT, p.lutStrength > 0, let lut = p.lut else { return base }
        let transformed = try applyCube(source, lut: lut, failure: "LUT 预览暂不可用；请关闭 LUT")
        guard p.lutStrength < 100 else { return transformed }
        let strength = p.lutStrength/100
        return blend(transformed, over: base, mask: solid([strength,strength,strength], extent: source.extent))
    }
    static func makePreview(_ source: CIImage, parameters p: MonitorParameters.Values, pixelFormat: OSType,
                            onFailure: (String) -> Void = { _ in }) throws -> CIImage {
        try MonitorParameters.validate(p)
        var display = source
        let nikonActive = p.lutEnabled && p.canApplyLUT && p.lut?.requiresNLog == true
        if p.preset.isNLog, p.nLogViewAssist, !nikonActive || p.lutStrength < 100 {
            let videoRange: Bool
            switch p.nLogCodeRange {
            case .decoded: videoRange = pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            case .video: videoRange = true
            case .full: videoRange = false
            }
            do { display = try applyCube(source, lut: videoRange ? nLogVideoCube : nLogFullCube,
                                         failure: "N-Log View Assist 暂不可用") }
            catch {
                onFailure("N-Log SDR 基础预览未应用：\(error.localizedDescription)")
                if !nikonActive { return source }
            }
        }
        // Nikon's cubes read the normalized N-Log signal. Blend their output against the normal preview.
        do { return try applyLUT(nikonActive ? source : display, parameters: p, blendBase: display) }
        catch { onFailure("LUT 未应用：\(error.localizedDescription)；显示基础画面。"); return display }
    }
    static func gray(_ signal: CIImage, coefficients c: [Double] = MonitorStatistics.coefficients) -> CIImage {
        let vector = CIVector(x: c[0], y: c[1], z: c[2], w: 0)
        return signal.applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1), "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            .applyingFilter("CIColorMatrix", parameters: ["inputRVector": vector, "inputGVector": vector, "inputBVector": vector])
    }
    static func threshold(_ gray: CIImage, at value: Double) -> CIImage {
        gray.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": value]).cropped(to: gray.extent)
    }
    static func solid(_ rgb: [Double], extent: CGRect) -> CIImage {
        CIImage(color: CIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1, colorSpace: signalSpace)!).cropped(to: extent)
    }
    static func blend(_ foreground: CIImage, over background: CIImage, mask: CIImage) -> CIImage {
        foreground.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: background, kCIInputMaskImageKey: mask]).cropped(to: background.extent)
    }
    static func makeTools(signal: CIImage, display: CIImage, parameters p: MonitorParameters.Values, onFailure: (String) -> Void = { _ in }) throws -> CIImage {
        try MonitorParameters.validate(p)
        guard p.preset != .unknown else { return display }
        let coefficients = p.preset.lumaCoefficients
        let extent = signal.extent, luma = gray(signal, coefficients: coefficients)
        var result = display
        if p.falseColorEnabled {
            // Replacing every greater-or-equal interval produces discrete bands, never gradient interpolation.
            result = solid(FalseColorScale.bands[0].rgb, extent: extent)
            for band in FalseColorScale.bands.dropFirst() {
                result = blend(solid(band.rgb, extent: extent), over: result, mask: threshold(luma, at: Double(band.lower)/100))
            }
        }
        if p.zebraEnabled {
            let stripeWidth = p.zebraStyle == .fine ? 4 : 12
            if let stripes = CIFilter(name: "CIStripesGenerator", parameters: ["inputColor0": CIColor.black, "inputColor1": CIColor.white, "inputWidth": stripeWidth, "inputSharpness": 1])?.outputImage {
                result = blend(stripes.transformed(by: CGAffineTransform(rotationAngle: .pi/4)).cropped(to: extent), over: result, mask: threshold(luma, at: p.zebraThreshold/100))
            } else { onFailure("斑马暂不可用：系统滤镜不可用。") }
        }
        if p.peakEnabled && p.peakStrength > 0 {
            let edges = signal.clampedToExtent().applyingFilter("CIEdges", parameters: ["inputIntensity": 1]).cropped(to: extent)
            // Fixed source-pixel edge detector; strength changes overlay opacity, not sampling scale or threshold.
            let mask = threshold(gray(edges, coefficients: coefficients), at: 0.08).applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: p.peakStrength/100, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: p.peakStrength/100, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: p.peakStrength/100, w: 0)])
            result = blend(solid(p.peakColor.rgb, extent: extent), over: result, mask: mask)
        }
        return result.cropped(to: extent)
    }
    static func sampleSignal(_ signal: CIImage, context: CIContext, coefficients: [Double] = MonitorStatistics.coefficients) throws -> MonitorStatistics {
        let extent = signal.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width == extent.width.rounded(), extent.height == extent.height.rounded(), extent.width > 0, extent.height > 0, extent.width <= 16384, extent.height <= 16384 else { throw MonitorError.invalid("统计源尺寸无效") }
        guard coefficients.count == 3, coefficients.allSatisfy({ $0.isFinite && $0 >= 0 }), coefficients[0] < 1, coefficients[2] < 1,
              abs(coefficients.reduce(0,+)-1) < 0.0001 else { throw MonitorError.invalid("亮度统计系数无效") }
        let grid = try MonitorSampleGrid(width: Int(extent.width), height: Int(extent.height))
        let w = grid.width, h = grid.height
        let small = signal.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)).samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: Double(w)/extent.width, y: Double(h)/extent.height))
        var rgba = [UInt8](repeating: 0, count: w*h*4)
        context.render(small, toBitmap: &rgba, rowBytes: w*4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: signalSpace)
        var channels = [vImagePixelCount](repeating: 0, count: 4*256)
        let error = rgba.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress!, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w*4)
            return channels.withUnsafeMutableBufferPointer { bins in
                var pointers = (0..<4).map { Optional(bins.baseAddress!.advanced(by: $0*256)) }
                return pointers.withUnsafeMutableBufferPointer { vImageHistogramCalculation_ARGB8888(&buffer, $0.baseAddress!, vImage_Flags(kvImageDoNotTile)) }
            }
        }
        guard error == kvImageNoError else { throw MonitorError.invalid("直方图计算失败：\(error)") }
        var luma = [UInt32](repeating: 0, count: 256), wave = [UInt32](repeating: 0, count: 256*256)
        var rgbWave = [[UInt32]](repeating: [UInt32](repeating: 0, count: 256*256), count: 3)
        var chroma = [UInt32](repeating: 0, count: 128*128)
        let c = coefficients
        for row in 0..<h { for x in 0..<w {
            let i = (row*w+x)*4
            let red = Double(rgba[i])/255, green = Double(rgba[i+1])/255, blue = Double(rgba[i+2])/255
            let y = c[0]*red+c[1]*green+c[2]*blue
            let bin = MonitorStatistics.bucket(y), column = min(255, Int((Double(x)+0.5)*256/Double(w)))
            luma[bin] += 1; wave[bin*256+column] += 1
            for channel in 0..<3 { rgbWave[channel][Int(rgba[i+channel])*256+column] += 1 }
            chroma[MonitorStatistics.chromaIndex(red: red, green: green, blue: blue, coefficients: c)] += 1
        } }
        // The buffer is RGBA: vImage channel zero is R, regardless of the function's ARGB name.
        let rgb = (0..<3).map { channel in (0..<256).map { UInt32(channels[channel*256+$0]) } }
        return MonitorStatistics(width: w, height: h, luma: luma, rgb: rgb, waveform: wave, rgbWaveform: rgbWave, chroma: chroma)
    }
    static func colorInfo(_ buffer: CVPixelBuffer) -> MonitorColorInfo {
        func attachment(_ key: CFString) -> String { CVBufferCopyAttachment(buffer, key, nil).map { String(describing: $0) } ?? "未知" }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        return MonitorColorInfo(primaries: attachment(kCVImageBufferColorPrimariesKey), transfer: attachment(kCVImageBufferTransferFunctionKey), matrix: attachment(kCVImageBufferYCbCrMatrixKey),
            range: format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? "视频范围 16–235" : format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? "全范围 0–255" : "未知", pixelFormat: String(format: "%08x", format))
    }
    static func makeSignalImage(_ buffer: CVPixelBuffer, preset: MonitorPreset) throws -> CIImage {
        guard preset != .unknown else { throw MonitorError.invalid("请选择明确的输入预设") }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].contains(format),
              CVPixelBufferGetPlaneCount(buffer) == 2, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw MonitorError.invalid("输入不是可共享的 NV12 图像") }
        let lease = Unmanaged.passRetained(MonitorPlaneLease(buffer))
        var planes = (0..<2).map { CVPixelBufferGetBaseAddressOfPlane(buffer, $0) }
        var widths = (0..<2).map { CVPixelBufferGetWidthOfPlane(buffer, $0) }
        var heights = (0..<2).map { CVPixelBufferGetHeightOfPlane(buffer, $0) }
        var rows = (0..<2).map { CVPixelBufferGetBytesPerRowOfPlane(buffer, $0) }
        var result: CVPixelBuffer?
        // IOSurface wrappers may reuse the original CVBuffer attachments. A planar header is independent.
        let status = CVPixelBufferCreateWithPlanarBytes(nil, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), format,
            nil, 0, 2, &planes, &widths, &heights, &rows, { ref, _, _, _, _ in
                if let ref { Unmanaged<MonitorPlaneLease>.fromOpaque(ref).release() }
            }, lease.toOpaque(), nil, &result)
        guard status == kCVReturnSuccess, let wrapped = result else { lease.release(); throw MonitorError.invalid("无法创建独立输入解释") }
        for mode: CVAttachmentMode in [.shouldPropagate, .shouldNotPropagate] {
            if let attachments = CVBufferCopyAttachments(buffer, mode) { CVBufferSetAttachments(wrapped, attachments, mode) }
        }
        // Override only this independent attachment view; the decoder's original bytes and metadata remain untouched.
        for key in [kCVImageBufferCGColorSpaceKey, kCVImageBufferICCProfileKey, kCVImageBufferGammaLevelKey] { CVBufferRemoveAttachment(wrapped, key) }
        CVBufferSetAttachment(wrapped, kCVImageBufferColorPrimariesKey, preset.isNLog ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(wrapped, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        let matrix = preset.isNLog ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : preset == .rec601 ? kCVImageBufferYCbCrMatrix_ITU_R_601_4 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
        CVBufferSetAttachment(wrapped, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        // The explicit working tag keeps decoded N-Log RGB as encoded numeric values; it must not be gamma-decoded as Rec.2020.
        // Core Image still uses the wrapper's BT.2020 NCL matrix and the pixel format's real full/video range for YCbCr conversion.
        return CIImage(cvPixelBuffer: wrapped, options: [.colorSpace: signalSpace])
    }
}

#if os(iOS)
import UIKit
import SwiftUI
import MetalKit

struct MonitorView: UIViewRepresentable {
    @ObservedObject var session: MonitorSession
    func makeUIView(context: Context) -> MonitorSurface { MonitorSurface(session: session) }
    func updateUIView(_ view: MonitorSurface, context: Context) {}
}

final class MonitorSurface: UIView, MTKViewDelegate {
    private struct Job {
        let frame: DecodedFrame
        let parameters: MonitorParameters
        let viewport: MonitorRect
        let safeBounds: MonitorRect
        let pixelSize: CGSize
    }
    private let session: MonitorSession
    private let metalView: MTKView
    private let curtain = UIView()
    private let queue: MTLCommandQueue?
    private let context: CIContext?
    private let rendering = DispatchQueue(label: "seemo.monitor.gpu", qos: .userInteractive)
    private let gate = MonitorWorkGate<Job>()
    private let statisticsGate = MonitorWorkGate<Job>()
    private let statisticsQueue = DispatchQueue(label: "seemo.monitor.statistics", qos: .utility)
    private let statisticsContext: CIContext?
    private var cadence = MonitorStatisticsCadence() // Main thread only.
    private var previousStatistics = 0.0
    private var geometryState = MonitorGeometryState() // Accessed only on the serial rendering queue.
    private var timer: Timer?
    private var current: DecodedFrame?
    private var presentedSourceTime: Double?
    private var lastIdentity: MonitorWorkGate<Job>.Identity?
    private var lastSize = CGSize.zero
    private var needsRedraw = true
    private var drawingWork: MonitorWorkGate<Job>.Work?

    init(session: MonitorSession) {
        self.session = session
        let device = MTLCreateSystemDefaultDevice()
        metalView = MTKView(frame: .zero, device: device)
        queue = device?.makeCommandQueue()
        context = queue.map { CIContext(mtlCommandQueue: $0, options: [.workingColorSpace: MonitorImagePipeline.signalSpace, .outputColorSpace: MonitorImagePipeline.signalSpace, .cacheIntermediates: false]) }
        statisticsContext = device.map { CIContext(mtlDevice: $0, options: [.workingColorSpace: MonitorImagePipeline.signalSpace, .outputColorSpace: MonitorImagePipeline.signalSpace, .cacheIntermediates: false, .useSoftwareRenderer: false]) }
        super.init(frame: .zero)
        metalView.delegate = self
        backgroundColor = .black
        metalView.isPaused = true; metalView.enableSetNeedsDisplay = false
        metalView.framebufferOnly = false; metalView.colorPixelFormat = .bgra8Unorm
        metalView.autoResizeDrawable = true
        metalView.layer.contentsGravity = .resizeAspect
        (metalView.layer as? CAMetalLayer)?.colorspace = MonitorImagePipeline.signalSpace
        metalView.layer.isOpaque = true
        addSubview(metalView)
        curtain.backgroundColor = .black; curtain.isUserInteractionEnabled = false; addSubview(curtain)
        session.invalidateMonitor = { [weak self] in self?.invalidate() }
        session.invalidateMonitorParameters = { [weak self] in
            guard let self else { return }
            self.invalidateDrawable()
            let s = session.admission.snapshot()
            self.statisticsGate.configure(.init(epoch: s.epoch, revision: s.revision, parameters: session.monitorParameters.version), active: false)
            session.clearStatistics()
        }
        session.resumeStatistics = { [weak self] in
            guard let self else { return }; self.cadence.resume(); self.previousStatistics = 0
            let s = session.admission.snapshot()
            self.statisticsGate.configure(.init(epoch: s.epoch, revision: s.revision, parameters: session.monitorParameters.version), active: false)
            session.clearStatistics(); session.statisticsState = "正在恢复 · 等待新统计"
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unsupported") }
    override func layoutSubviews() {
        super.layoutSubviews(); metalView.frame = bounds; curtain.frame = bounds
        if lastSize != bounds.size {
            lastSize = bounds.size
            invalidateDrawable()
        }
    }
    private func invalidateDrawable() {
        needsRedraw = true
        let state = session.admission.snapshot()
        gate.configure(.init(epoch: state.epoch, revision: state.revision, parameters: session.monitorParameters.version), active: false)
    }
    override func didMoveToWindow() {
        super.didMoveToWindow(); timer?.invalidate(); timer = nil
        if window != nil {
            let timer = Timer(timeInterval: 1/60, repeats: true) { [weak self] _ in self?.tick() }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        else { invalidate() }
    }
    func invalidate() {
        dispatchPrecondition(condition: .onQueue(.main))
        hidePresentation()
        let s = session.admission.snapshot()
        gate.configure(.init(epoch: s.epoch, revision: s.revision, parameters: session.monitorParameters.version), active: false)
        statisticsGate.configure(.init(epoch: s.epoch, revision: s.revision, parameters: session.monitorParameters.version), active: false)
        session.clearStatistics()
        current = nil; needsRedraw = true
    }
    private func hidePresentation() {
        curtain.isHidden = false
        presentedSourceTime = nil
        if session.monitorVisible { session.monitorVisible = false }
        if session.monitorGeometry != nil { session.monitorGeometry = nil }
        if session.live { session.live = false }
    }
    private func tick() {
        dispatchPrecondition(condition: .onQueue(.main))
        session.refresh()
        let now = ProcessInfo.processInfo.systemUptime
        let state = session.admission.snapshot()
        let identity = MonitorWorkGate<Job>.Identity(epoch: state.epoch, revision: state.revision, parameters: session.monitorParameters.version)
        let valid = session.running && state.active && state.signal != false && window != nil && bounds.width > 0 && bounds.height > 0
        if identity != lastIdentity {
            let sourceChanged = lastIdentity?.epoch != identity.epoch || lastIdentity?.revision != identity.revision
            if sourceChanged { hidePresentation(); current = nil; cadence.resume(); previousStatistics = 0 }
            session.clearStatistics()
            needsRedraw = true; lastIdentity = identity
        }
        if let presentedSourceTime, !MonitorFreshness.source(received: presentedSourceTime, now: now) { hidePresentation() }
        gate.configure(identity, active: valid)
        let p = session.monitorParameters.values
        let statisticsActive = valid && p.preset != .unknown && p.hasActiveScopes && !cadence.paused
        statisticsGate.configure(.init(epoch: identity.epoch, revision: identity.revision, parameters: identity.parameters), active: statisticsActive)
        if !statisticsActive {
            session.clearStatistics()
            let state = cadence.paused ? "统计已暂停 · 陈旧 · 点击恢复统计" : p.preset == .unknown ? "输入色彩未校验 · 暂无统计" : "暂无统计"
            if session.statisticsState != state { session.statisticsState = state }
        }
        guard valid else { current = nil; hidePresentation(); return }
        if let frame = session.takeFrame(), session.admission.acceptsForDisplay(frame.token) { current = frame; needsRedraw = true }
        guard let frame = current, session.admission.acceptsForDisplay(frame.token), MonitorFreshness.source(received: frame.stamp.received, now: now) else {
            hidePresentation(); current = nil; return
        }
        let viewport = MonitorRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        let safe = safeAreaLayoutGuide.layoutFrame.insetBy(dx: 16, dy: 16)
        guard safe.width > 0, safe.height > 0 else { return }
        let job = Job(frame: frame, parameters: session.monitorParameters, viewport: viewport,
                      safeBounds: MonitorRect(x: safe.minX, y: safe.minY, width: safe.width, height: safe.height), pixelSize: metalView.drawableSize)
        if statisticsActive, cadence.admit(frame: frame.id, received: frame.stamp.received, now: ProcessInfo.processInfo.systemUptime), let work = statisticsGate.offer(job, frameID: frame.id) { calculateStatistics(work) }
        guard needsRedraw else { return }
        needsRedraw = false
        if let work = gate.offer(job, frameID: frame.id) { encode(work) }
    }
    private func calculateStatistics(_ work: MonitorWorkGate<Job>.Work) {
        statisticsQueue.async { [weak self] in
            guard let self else { return }
            let job = work.payload, ticket = work.ticket, started = ProcessInfo.processInfo.systemUptime
            var result: MonitorStatistics?, failure: String?
            if self.statisticsGate.accepts(ticket), self.session.admission.accepts(job.frame.token), MonitorStatistics.fresh(received: job.frame.stamp.received, sampled: started, now: started) {
                do {
                    guard let context = self.statisticsContext else { throw MonitorError.invalid("统计 GPU 不可用") }
                    let signal = try MonitorImagePipeline.makeSignalImage(job.frame.image, preset: job.parameters.values.preset)
                    let source = CVImageBufferGetCleanRect(job.frame.image).intersection(signal.extent)
                    result = try MonitorImagePipeline.sampleSignal(signal.cropped(to: source), context: context,
                                                                   coefficients: job.parameters.values.preset.lumaCoefficients)
                } catch { failure = "统计暂不可用：\(error)。" }
            }
            let completed = ProcessInfo.processInfo.systemUptime
            let accepted = self.statisticsGate.accepts(ticket) && self.session.admission.accepts(job.frame.token)
            DispatchQueue.main.async {
                if accepted, self.statisticsGate.accepts(ticket), self.session.running, self.session.admission.accepts(job.frame.token), self.session.monitorParameters.version == ticket.identity.parameters {
                    let thermal = ProcessInfo.processInfo.thermalState
                    self.cadence.completed(duration: completed-started, thermalPressure: thermal == .serious || thermal == .critical)
                    if self.cadence.paused {
                        self.session.clearStatistics(); self.session.statisticsState = "统计已暂停 · 陈旧 · 点击恢复统计"
                        self.statisticsGate.configure(ticket.identity, active: false)
                    } else if let result, MonitorStatistics.fresh(received: job.frame.stamp.received, sampled: started, now: ProcessInfo.processInfo.systemUptime) {
                        let now = ProcessInfo.processInfo.systemUptime
                        let hz = self.previousStatistics > 0 ? 1/max(0.001, now-self.previousStatistics) : 0
                        self.previousStatistics = now
                        self.session.statisticsSnapshot = MonitorStatisticsSnapshot(statistics: result, epoch: ticket.identity.epoch, revision: ticket.identity.revision, parameters: ticket.identity.parameters, frameID: ticket.frameID, received: job.frame.stamp.received, sampled: started, published: now, actualHz: hz)
                        self.session.statisticsState = self.cadence.hz == 2 ? "降频 · 2Hz · 统计刷新已降低，保持实时监看。" : "统计运行 · 目标5Hz"
                        let counters = self.statisticsGate.counters
                        let rate = hz > 0 ? String(format: "实测 %.1fHz", hz) : "首个样本 · 等待刷新率"
                        self.session.statisticsMetrics = rate + String(format: " · 处理 %.1fms · 源年龄 %.0fms · 采样至发布 %.0fms · 替换 %llu · 容量高水位 %d/2", (completed-started)*1000, (now-job.frame.stamp.received)*1000, (now-started)*1000, counters.replaced, counters.highWater)
                    } else if let failure { self.session.clearStatistics(); self.session.statisticsState = failure }
                }
                if let next = self.statisticsGate.finish(ticket) { self.calculateStatistics(next) }
            }
        }
    }
    private func encode(_ work: MonitorWorkGate<Job>.Work) {
        dispatchPrecondition(condition: .onQueue(.main))
        // MTKView releases its cached currentDrawable when draw(in:) returns; every job gets a real draw cycle.
        drawingWork = work; metalView.draw()
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { needsRedraw = true }
    func draw(in view: MTKView) {
        guard let work = drawingWork else { return }
        drawingWork = nil
        guard let drawable = view.currentDrawable else { finish(work, error: "GPU 显示目标不可用"); return }
        encode(work, drawable: drawable)
    }
    private func encode(_ work: MonitorWorkGate<Job>.Work, drawable: CAMetalDrawable) {
        rendering.async { [weak self] in
            guard let self else { return }
            let job = work.payload, ticket = work.ticket
            guard self.gate.accepts(ticket), self.session.admission.accepts(job.frame.token) else { self.finish(work); return }
            do {
                guard let context = self.context, let queue = self.queue, let command = queue.makeCommandBuffer() else { throw MonitorError.invalid("GPU 不可用") }
                let image = job.parameters.values.preset == .unknown ? CIImage(cvPixelBuffer: job.frame.image) : try MonitorImagePipeline.makeSignalImage(job.frame.image, preset: job.parameters.values.preset)
                let clean = CVImageBufferGetCleanRect(job.frame.image).intersection(image.extent)
                try self.geometryState.update(source: MonitorRect(x: clean.minX, y: clean.minY, width: clean.width, height: clean.height), viewport: job.viewport, safeBounds: job.safeBounds, parameters: job.parameters.values)
                guard let geometry = self.geometryState.geometry else { throw MonitorError.invalid("无有效源图几何") }
                let pixelScale = job.pixelSize.width/job.viewport.width
                func project(_ point: MonitorPoint) -> CGPoint {
                    let q = geometry.project(point)
                    return CGPoint(x: q.x*pixelScale, y: (job.viewport.height-q.y)*pixelScale)
                }
                let o = project(.zero), x = project(MonitorPoint(x: 1, y: 0)), y = project(MonitorPoint(x: 0, y: 1))
                let transform = CGAffineTransform(a: x.x-o.x, b: x.y-o.y, c: y.x-o.x, d: y.y-o.y, tx: o.x, ty: o.y)
                let screen = geometry.screen
                let clip = CGRect(x: screen.x*pixelScale, y: (job.viewport.height-screen.maxY)*pixelScale, width: screen.width*pixelScale, height: screen.height*pixelScale)
                let canvas = CGRect(origin: .zero, size: job.pixelSize)
                let source = image.cropped(to: clean)
                var toolFailure = ""
                var display = source
                do { display = try MonitorImagePipeline.makePreview(source, parameters: job.parameters.values,
                                                                     pixelFormat: CVPixelBufferGetPixelFormatType(job.frame.image)) { toolFailure = $0 } }
                catch { toolFailure = "预览参数无效：\(error.localizedDescription)；显示原画面。" }
                let tools = try MonitorImagePipeline.makeTools(signal: source, display: display, parameters: job.parameters.values) { toolFailure = $0 }
                let failure = toolFailure
                DispatchQueue.main.async {
                    if self.gate.accepts(ticket), self.session.toolFailure != failure { self.session.toolFailure = failure }
                }
                let output = tools.cropped(to: clean).transformed(by: transform).cropped(to: clip)
                    .composited(over: CIImage(color: .black).cropped(to: canvas))
                context.render(output, to: drawable.texture, commandBuffer: command, bounds: canvas, colorSpace: MonitorImagePipeline.signalSpace)
                guard self.gate.accepts(ticket), self.session.admission.acceptsForDisplay(job.frame.token) else { self.finish(work); return }
                #if DEBUG && COLOR_VALIDATION
                self.session.colorValidation.observe(job.frame, parameters: job.parameters.values, signal: source, preview: display,
                    output: output, canvas: canvas, transform: transform, clip: clip, renderContext: context,
                    target: drawable.texture, command: command, toolFailure: failure) {
                        [admission = self.session.admission, token = job.frame.token] in admission.acceptsForDisplay(token)
                    }
                #endif
                let submitted = ProcessInfo.processInfo.systemUptime
                self.session.monitorSubmitted(job.frame)
                command.present(drawable)
                command.addCompletedHandler { [weak self, image] buffer in
                    // Both the original decode frame and the independent image/plane lease survive the GPU command.
                    withExtendedLifetime(image) {
                        guard let self else { return }
                        let completed = ProcessInfo.processInfo.systemUptime
                        let success = buffer.status == .completed
                        let duration = max(0, buffer.gpuEndTime-buffer.gpuStartTime)
                        let error = buffer.error?.localizedDescription ?? "GPU command 未成功完成"
                        DispatchQueue.main.async {
                            if self.gate.accepts(ticket), self.session.admission.acceptsForDisplay(job.frame.token), self.session.running {
                                if success, MonitorFreshness.completed(received: job.frame.stamp.received, submitted: submitted, completed: completed, now: ProcessInfo.processInfo.systemUptime) {
                                    self.session.monitorCompleted(job.frame, version: ticket.identity.parameters, submitted: submitted, completed: completed, gpuDuration: duration,
                                        counters: self.gate.counters, geometry: geometry, color: MonitorImagePipeline.colorInfo(job.frame.image))
                                    // Recheck immediately before exposing the drawable; old completions never uncover it.
                                    if self.gate.accepts(ticket), self.session.admission.acceptsForDisplay(job.frame.token) {
                                        self.presentedSourceTime = job.frame.stamp.received
                                        self.curtain.isHidden = true
                                        if !self.session.monitorVisible { self.session.monitorVisible = true }
                                    } else {
                                        self.hidePresentation()
                                    }
                                } else if !success { self.fail(error, frame: job.frame, version: job.parameters.version) }
                            }
                            if let next = self.gate.finish(ticket) { self.encode(next) }
                        }
                    }
                }
                command.commit()
            } catch { self.finish(work, error: String(describing: error)) }
        }
    }
    private func finish(_ work: MonitorWorkGate<Job>.Work, error: String? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let error, self.gate.accepts(work.ticket) { self.fail(error, frame: work.payload.frame, version: work.payload.parameters.version) }
            if let next = self.gate.finish(work.ticket) { self.encode(next) }
        }
    }
    private func fail(_ error: String, frame: DecodedFrame, version: UInt64) {
        invalidate(); session.monitorFailure = "画面暂不可用：\(error)。"; session.displayFailed(error, frame: frame, version: version)
    }
    deinit { timer?.invalidate() }
}
#endif

#if MONITOR_IMAGE_CHECKS
@main enum MonitorImageChecks {
    static func main() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw MonitorError.invalid("GPU unavailable") }
        let context = CIContext(mtlCommandQueue: queue, options: [.workingColorSpace: MonitorImagePipeline.signalSpace, .cacheIntermediates: false, .useSoftwareRenderer: false])
        func bitmap(_ image: CIImage, width: Int, height: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width*height*4)
            context.render(image, toBitmap: &bytes, rowBytes: width*4, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: MonitorImagePipeline.signalSpace)
            return bytes
        }
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1, colorSpace: MonitorImagePipeline.signalSpace)!).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 4))
        // LUT checks use the same production GPU render path, and require a completed hardware command.
        func gpuLUT(_ image: CIImage) throws -> [UInt8] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 4, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]; d.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: d), let command = queue.makeCommandBuffer() else { throw MonitorError.invalid("LUT GPU allocation failed") }
            context.render(image, to: texture, commandBuffer: command, bounds: CGRect(x: 0, y: 0, width: 16, height: 4), colorSpace: MonitorImagePipeline.signalSpace)
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, command.gpuEndTime > command.gpuStartTime else { throw MonitorError.invalid("LUT GPU command did not execute") }
            var bytes = [UInt8](repeating: 0, count: 16*4*4)
            texture.getBytes(&bytes, bytesPerRow: 64, from: MTLRegionMake2D(0, 0, 16, 4), mipmapLevel: 0)
            return bytes
        }
        let nLogGrayCode = 650*pow(0.18+0.0075, 1.0/3.0)
        guard abs(MonitorImagePipeline.nLogReflectance(code: nLogGrayCode)-0.18) < 1e-12 else { throw MonitorError.invalid("Nikon N-Log 18% inverse fixture") }
        let expectedNeutral = MonitorImagePipeline.nLogViewRGB([nLogGrayCode/1023, nLogGrayCode/1023, nLogGrayCode/1023], videoRange: false)
        let expectedVideoNeutral = MonitorImagePipeline.nLogViewRGB([(nLogGrayCode-64)/876, (nLogGrayCode-64)/876, (nLogGrayCode-64)/876], videoRange: true)
        guard zip(expectedNeutral, expectedVideoNeutral).allSatisfy({ abs($0-$1) < 1e-6 }),
              expectedNeutral.allSatisfy({ abs($0-0.409008) < 0.0001 }) else { throw MonitorError.invalid("N-Log range scaling or neutral shoulder fixture") }
        let nLogBlack = MonitorImagePipeline.nLogViewRGB([0,0,0], videoRange: false)
        let nLogHighlight = MonitorImagePipeline.nLogViewRGB([1,1,1], videoRange: false)
        let nLogColor = MonitorImagePipeline.nLogViewRGB([0.72,0.45,0.22], videoRange: false)
        guard zip(nLogBlack, expectedNeutral).allSatisfy({ $0 < $1 }), zip(expectedNeutral, nLogHighlight).allSatisfy({ $0 < $1 && $1 < 1 }),
              nLogColor.allSatisfy({ $0.isFinite && (0...1).contains($0) }) && nLogColor[0] > nLogColor[1] && nLogColor[1] > nLogColor[2] else {
            throw MonitorError.invalid("N-Log endpoint/highlight/gamut fixture")
        }
        var nLogParameters = MonitorParameters.Values(); nLogParameters.preset = .nLog
        let nLogFullSource = MonitorImagePipeline.solid([nLogGrayCode/1023, nLogGrayCode/1023, nLogGrayCode/1023], extent: white.extent)
        let nLogFullPreview = try gpuLUT(MonitorImagePipeline.makePreview(nLogFullSource, parameters: nLogParameters, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        let nLogVideoSource = MonitorImagePipeline.solid([(nLogGrayCode-64)/876, (nLogGrayCode-64)/876, (nLogGrayCode-64)/876], extent: white.extent)
        let nLogVideoPreview = try gpuLUT(MonitorImagePipeline.makePreview(nLogVideoSource, parameters: nLogParameters, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        for output in [nLogFullPreview, nLogVideoPreview] { for i in stride(from: 0, to: output.count, by: 4) {
            guard (0..<3).allSatisfy({ abs(Int(output[i+$0])-104) <= 4 }), output[i+3] == 255 else { throw MonitorError.invalid("Metal N-Log neutral conversion fixture") }
        } }
        nLogParameters.nLogCodeRange = .video
        let forcedVideoPreview = try gpuLUT(MonitorImagePipeline.makePreview(nLogVideoSource, parameters: nLogParameters, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        guard forcedVideoPreview == nLogVideoPreview else { throw MonitorError.invalid("explicit N-Log video code range override ignored") }
        nLogParameters.nLogCodeRange = .decoded
        let nLogColorSource = MonitorImagePipeline.solid([0.72,0.45,0.22], extent: white.extent)
        let nLogColorPreview = try gpuLUT(MonitorImagePipeline.makePreview(nLogColorSource, parameters: nLogParameters, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        for channel in 0..<3 { guard abs(Int(nLogColorPreview[channel])-Int((nLogColor[channel]*255).rounded())) <= 8 else {
            throw MonitorError.invalid("Metal N-Log colored conversion fixture: \(Array(nLogColorPreview.prefix(3))) vs \(nLogColor)")
        } }
        nLogParameters.nLogViewAssist = false
        guard try gpuLUT(MonitorImagePipeline.makePreview(nLogFullSource, parameters: nLogParameters, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) == gpuLUT(nLogFullSource) else {
            throw MonitorError.invalid("disabling N-Log View Assist changed encoded preview")
        }
        let nikonDirectory = URL(fileURLWithPath: "resources/3DLUT", isDirectory: true)
        var nikon = nLogParameters
        nikon.nLogViewAssist = true; nikon.lutEnabled = true
        for entry in MonitorLUTStore.nikonEntries {
            var cube = try CubeLUTParser.parse(MonitorLUTStore.read(nikonDirectory.appendingPathComponent(entry.name)), id: entry.id)
            guard cube.dimension == 33 else { throw MonitorError.invalid("Nikon LUT grid: \(entry.name)") }
            cube.requiresNLog = true
            nikon.lut = cube
            let direct = try gpuLUT(MonitorImagePipeline.applyLUT(nLogColorSource, parameters: nikon))
            for preset in [MonitorPreset.nLog, .nRawNLog, .rec709] {
                nikon.preset = preset
                let actual = try gpuLUT(MonitorImagePipeline.makePreview(nLogColorSource, parameters: nikon, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
                let expected = preset.isNLog ? direct : try gpuLUT(nLogColorSource)
                guard actual == expected else { throw MonitorError.invalid("Nikon LUT input stage: \(entry.name), \(preset)") }
            }
            nikon.preset = .nLog
        }
        nikon.lutStrength = 0
        guard try gpuLUT(MonitorImagePipeline.makePreview(nLogColorSource, parameters: nikon, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) == nLogColorPreview else {
            throw MonitorError.invalid("Zero Nikon LUT strength did not preserve the base preview")
        }
        print("Nikon LUT checks passed: five 33³ files, direct N-Log/N-RAW input, SDR bypass, base preview at zero strength")
        var identityRows = "LUT_3D_SIZE 2\n", swapRows = "LUT_3D_SIZE 2\n"
        for b in 0...1 { for g in 0...1 { for r in 0...1 {
            identityRows += "\(r) \(g) \(b)\n"; swapRows += "\(b) \(g) \(r)\n"
        } } }
        var lutParameters = MonitorParameters.Values(); lutParameters.preset = .rec709; lutParameters.lutEnabled = true
        lutParameters.lut = try CubeLUTParser.parse(Data(identityRows.utf8))
        let lutSource = MonitorImagePipeline.solid([0.2,0.4,0.8], extent: white.extent)
        let rawLUTSource = try gpuLUT(lutSource)
        let identityOutput = try gpuLUT(MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters))
        guard zip(rawLUTSource, identityOutput).allSatisfy({ abs(Int($0)-Int($1)) <= 2 }) else { throw MonitorError.invalid("identity LUT changed nonlinear709 >2/255") }
        lutParameters.lut = try CubeLUTParser.parse(Data(swapRows.utf8))
        let swappedOutput = try gpuLUT(MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters))
        for i in stride(from: 0, to: swappedOutput.count, by: 4) {
            guard abs(Int(swappedOutput[i])-204) <= 2, abs(Int(swappedOutput[i+1])-102) <= 2, abs(Int(swappedOutput[i+2])-51) <= 2, swappedOutput[i+3] == 255 else { throw MonitorError.invalid("LUT swap/axis/alpha failed") }
        }
        lutParameters.lutStrength = 0
        guard try gpuLUT(MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters)) == rawLUTSource else { throw MonitorError.invalid("zero LUT strength changed display") }
        lutParameters.lutStrength = 50
        let halfOutput = try gpuLUT(MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters))
        for i in stride(from: 0, to: halfOutput.count, by: 4) {
            guard halfOutput[i] > rawLUTSource[i], halfOutput[i] < swappedOutput[i],
                  halfOutput[i+2] < rawLUTSource[i+2], halfOutput[i+2] > swappedOutput[i+2] else { throw MonitorError.invalid("intermediate LUT strength did not blend display") }
        }
        lutParameters.lutStrength = 100
        let preLUTStats = try MonitorImagePipeline.sampleSignal(lutSource, context: context)
        for full in [false, true] {
            lutParameters.zebraEnabled = true; lutParameters.zebraThreshold = 10; lutParameters.peakEnabled = true
            lutParameters.falseColorEnabled = full; lutParameters.histogramEnabled = true; lutParameters.waveformEnabled = full
            lutParameters.zoom = full ? 4 : 1; lutParameters.pan = MonitorPoint(x: 1, y: -1)
            lutParameters.maskEnabled = full; lutParameters.safe80 = full; lutParameters.safe90 = full
            let display = try MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters)
            let composed = try gpuLUT(MonitorImagePipeline.makeTools(signal: lutSource, display: display, parameters: lutParameters))
            let unmodifiedDisplay = try gpuLUT(MonitorImagePipeline.makeTools(signal: lutSource, display: lutSource, parameters: lutParameters))
            guard composed == unmodifiedDisplay else { throw MonitorError.invalid("LUT changed pre-LUT zebra/false-color masks") }
            let stats = try MonitorImagePipeline.sampleSignal(lutSource, context: context)
            guard stats.rgb == preLUTStats.rgb, stats.luma == preLUTStats.luma, stats.waveform == preLUTStats.waveform,
                  stats.rgbWaveform == preLUTStats.rgbWaveform, stats.chroma == preLUTStats.chroma,
                  stats.count <= 65536 else { throw MonitorError.invalid("LUT combination changed original statistics/capacity") }
        }
        lutParameters.lutEnabled = false
        guard try gpuLUT(MonitorImagePipeline.applyLUT(lutSource, parameters: lutParameters)) == rawLUTSource else { throw MonitorError.invalid("closing LUT failed to restore display") }
        guard try gpuLUT(lutSource) == rawLUTSource else { throw MonitorError.invalid("LUT modified source pixels") }
        print("LUT GPU checks passed: identity/swap, 0/50/100 strength, opaque nonlinear709 <=2/255, close, typical/all-tools pre-LUT masks/statistics/source and fixed sample capacity")
        var tools = MonitorParameters.Values(); tools.preset = .rec709; tools.zebraEnabled = true; tools.zebraThreshold = 100
        let zebraWhite = try bitmap(MonitorImagePipeline.makeTools(signal: white, display: white, parameters: tools), width: 16, height: 4)
        guard zebraWhite.contains(0) else { throw MonitorError.invalid("zebra equality at 100% did not mark white") }
        let zebraCanvas = CIImage(color: CIColor.white).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        tools.zebraStyle = .fine
        let fineZebra = try bitmap(MonitorImagePipeline.makeTools(signal: zebraCanvas, display: zebraCanvas, parameters: tools), width: 64, height: 32)
        tools.zebraStyle = .wide
        let wideZebra = try bitmap(MonitorImagePipeline.makeTools(signal: zebraCanvas, display: zebraCanvas, parameters: tools), width: 64, height: 32)
        guard fineZebra != wideZebra && fineZebra.contains(0) && wideZebra.contains(0) else { throw MonitorError.invalid("zebra visual styles are not distinct") }
        let lumaRed = MonitorImagePipeline.solid([1,0,0], extent: white.extent)
        let sdrRedMask = bitmap(MonitorImagePipeline.threshold(MonitorImagePipeline.gray(lumaRed, coefficients: MonitorPreset.rec709.lumaCoefficients), at: 0.24), width: 16, height: 4)
        let logRedMask = bitmap(MonitorImagePipeline.threshold(MonitorImagePipeline.gray(lumaRed, coefficients: MonitorPreset.nLog.lumaCoefficients), at: 0.24), width: 16, height: 4)
        guard sdrRedMask[0] == 0 && logRedMask[0] == 255 else { throw MonitorError.invalid("SDR/N-Log luma coefficients not applied") }
        func uniform(_ value: Double, width: Int = 16, height: Int = 4) -> CIImage {
            MonitorImagePipeline.solid([value,value,value], extent: CGRect(x: 0, y: 0, width: width, height: height))
        }
        for percent in [0,5,20,40,60,80,95,100] {
            let t = Double(percent)/100
            for value in [max(0, t-0.0001), t, min(1, t+0.0001)] {
                let mask = bitmap(MonitorImagePipeline.threshold(MonitorImagePipeline.gray(uniform(value)), at: t), width: 16, height: 4)
                guard mask[0] == (value >= t ? 255 : 0) else { throw MonitorError.invalid("threshold ≥ boundary \(percent)% value \(value) returned \(mask[0])") }
            }
        }
        tools.zebraEnabled = false; tools.falseColorEnabled = true
        for percent in [0.0,4.99,5,19.99,20,39.99,40,59.99,60,79.99,80,94.99,95,99.99,100] {
            let image = uniform(percent/100)
            let output = try bitmap(MonitorImagePipeline.makeTools(signal: image, display: image, parameters: tools), width: 16, height: 4)
            let expected = FalseColorScale.band(percent/100).rgb.map { Int(($0*255).rounded()) }
            guard (0..<3).allSatisfy({ abs(Int(output[$0])-expected[$0]) <= 1 }) else { throw MonitorError.invalid("discrete false color \(percent)% returned \(Array(output.prefix(3))) expected \(expected)") }
        }
        for code in [0,12,13,50,51,101,102,152,153,203,204,242,243,255] {
            let image = uniform(Double(code)/255)
            let output = try bitmap(MonitorImagePipeline.makeTools(signal: image, display: image, parameters: tools), width: 16, height: 4)
            let expected = FalseColorScale.band(Double(code)/255).rgb.map { Int(($0*255).rounded()) }
            guard (0..<3).allSatisfy({ abs(Int(output[$0])-expected[$0]) <= 1 }) else { throw MonitorError.invalid("RGBA8 false color boundary code \(code)") }
        }
        tools.falseColorEnabled = false; tools.peakEnabled = true
        let flat = uniform(0.5, width: 32, height: 8), originalFlat = bitmap(flat, width: 32, height: 8)
        let flatPeak = try bitmap(MonitorImagePipeline.makeTools(signal: flat, display: flat, parameters: tools), width: 32, height: 8)
        guard flatPeak == originalFlat else { throw MonitorError.invalid("constant image falsely reports peaking") }
        let sharp = uniform(1, width: 16, height: 8).composited(over: uniform(0, width: 32, height: 8))
        let originalSharp = bitmap(sharp, width: 32, height: 8)
        for color in MonitorPeakColor.allCases {
            tools.peakColor = color
            var changes: [Int] = []
            for strength in [0.0,25,75] {
                tools.peakStrength = strength
                let output = try bitmap(MonitorImagePipeline.makeTools(signal: sharp, display: sharp, parameters: tools), width: 32, height: 8)
                changes.append(zip(output, originalSharp).reduce(0) { $0+abs(Int($1.0)-Int($1.1)) })
                if strength > 0 {
                    var changedPixel: Int?
                    for pixel in 0..<256 {
                        let index = pixel*4
                        if (0..<3).contains(where: { output[index+$0] != originalSharp[index+$0] }) { changedPixel = pixel; break }
                    }
                    guard let i = changedPixel else { throw MonitorError.invalid("sharp edge produced no peaking") }
                    let rgb = Array(output[i*4..<i*4+3])
                    let target = color.rgb
                    for a in 0..<3 { for b in 0..<3 where target[a] > target[b] { guard rgb[a] > rgb[b] else { throw MonitorError.invalid("peaking color channel order") } } }
                }
            }
            guard changes[0] == 0, changes[1] > 0, changes[2] >= changes[1] else { throw MonitorError.invalid("peaking zero/strength monotonicity") }
        }
        // Known RGBA byte order and spatial stripe: one shared readback for both scopes.
        let red = MonitorImagePipeline.solid([1,0,0], extent: CGRect(x: 0, y: 0, width: 4, height: 4))
        let redStats = try MonitorImagePipeline.sampleSignal(red, context: context)
        guard redStats.rgb[0][255] == 16, redStats.rgb[1][0] == 16, redStats.rgb[2][0] == 16, redStats.luma[MonitorStatistics.bucket(0.2126)] == 16,
              redStats.rgb.allSatisfy({ $0.reduce(0,+) == 16 }), redStats.waveform.reduce(0,+) == 16,
              redStats.rgbWaveform.allSatisfy({ $0.reduce(0,+) == 16 }), redStats.chroma.reduce(0,+) == 16,
              redStats.chroma[MonitorStatistics.chromaIndex(red: 1, green: 0, blue: 0, coefficients: MonitorStatistics.coefficients)] == 16 else { throw MonitorError.invalid("RGBA/vImage channel order or histogram/wave count") }
        for x in 0..<4 {
            let column = Int((Double(x)+0.5)*256/4)
            guard redStats.rgbWaveform[0][255*256+column] == 4,
                  redStats.rgbWaveform[1][column] == 4, redStats.rgbWaveform[2][column] == 4 else { throw MonitorError.invalid("solid RGB waveform bucket/x position") }
        }
        for channel in 0..<3 {
            var color = [0.0,0,0]; color[channel] = 1
            let image = MonitorImagePipeline.solid(color, extent: red.extent)
            let statistics = try MonitorImagePipeline.sampleSignal(image, context: context)
            for c in 0..<3 {
                guard statistics.rgb[c][c == channel ? 255 : 0] == 16,
                      statistics.rgbWaveform[c].reduce(0,+) == 16 else { throw MonitorError.invalid("pure RGB channel \(channel) mapped to wrong bucket") }
            }
        }
        let neutralStats = try MonitorImagePipeline.sampleSignal(uniform(0.5), context: context)
        guard neutralStats.chroma[64*128+64] == UInt32(neutralStats.count), neutralStats.chroma.reduce(0,+) == UInt32(neutralStats.count) else { throw MonitorError.invalid("neutral chroma did not map to vectorscope center") }
        var spatialPixels = [UInt8](repeating: 0, count: 6*2*4)
        for y in 0..<2 { for x in 0..<6 {
            let active = x/2, index = (y*6+x)*4
            spatialPixels[index+active] = 255; spatialPixels[index+3] = 255
        } }
        let spatialImage = CIImage(bitmapData: Data(spatialPixels), bytesPerRow: 6*4, size: CGSize(width: 6, height: 2), format: .RGBA8, colorSpace: MonitorImagePipeline.signalSpace)
        let spatialStats = try MonitorImagePipeline.sampleSignal(spatialImage, context: context)
        for x in 0..<6 { for channel in 0..<3 {
            let column = Int((Double(x)+0.5)*256/6), bin = channel == x/2 ? 255 : 0
            guard spatialStats.rgbWaveform[channel][bin*256+column] == 2 else { throw MonitorError.invalid("RGB waveform lost channel/x position") }
        } }
        let stripesStats = try MonitorImagePipeline.sampleSignal(sharp, context: context)
        for x in 0..<32 {
            let column = Int((Double(x)+0.5)*256/32), bin = x < 16 ? 255 : 0
            guard stripesStats.waveform[bin*256+column] == 8 else { throw MonitorError.invalid("waveform source x/brightness position") }
        }
        let horizontal = uniform(1, width: 32, height: 4).composited(over: uniform(0, width: 32, height: 8))
        let horizontalStats = try MonitorImagePipeline.sampleSignal(horizontal, context: context)
        for x in 0..<32 {
            let column = Int((Double(x)+0.5)*256/32)
            guard horizontalStats.waveform[column] == 4 && horizontalStats.waveform[255*256+column] == 4 else { throw MonitorError.invalid("horizontal stripes lost source spatial density") }
        }
        let width = 514, height = 2
        var pixels = [UInt8](repeating: 255, count: width*height*4)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 { pixels[(y*width+x)*4+c] = UInt8(x%256) } } }
        let samplingImage = CIImage(bitmapData: Data(pixels), bytesPerRow: width*4, size: CGSize(width: width, height: height), format: .RGBA8, colorSpace: MonitorImagePipeline.signalSpace)
        let sampled = try MonitorImagePipeline.sampleSignal(samplingImage, context: context)
        let sampleGrid = try MonitorSampleGrid(width: width, height: height)
        var expectedCounts = [UInt32](repeating: 0, count: 256)
        for x in 0..<sampleGrid.width { expectedCounts[sampleGrid.sourcePixel(x, sourceLength: width, sampleLength: sampleGrid.width)%256] += 1 }
        guard sampled.width == 256, sampled.height == 1, sampled.rgb.allSatisfy({ $0 == expectedCounts }), sampled.luma.reduce(0,+) == 256,
              sampled.waveform.reduce(0,+) == 256, sampled.rgbWaveform.allSatisfy({ $0.reduce(0,+) == 256 }),
              sampled.chroma.reduce(0,+) == 256 else { throw MonitorError.invalid("nearest sample centers/count disagrees with independently computed source pixels") }
        let translated = try MonitorImagePipeline.sampleSignal(samplingImage.transformed(by: CGAffineTransform(translationX: 13, y: 9)), context: context)
        guard translated.rgb == sampled.rgb && translated.waveform == sampled.waveform && translated.rgbWaveform == sampled.rgbWaveform && translated.chroma == sampled.chroma else { throw MonitorError.invalid("nonzero source origin changed whole-source sampling") }
        for value in [0.0,0.05,0.2,0.4,0.6,0.8,0.95,1] {
            let rgba = bitmap(uniform(value), width: 16, height: 4)
            guard abs(Double(rgba[0])/255-value) <= MonitorStatistics.quantizationBound+1e-7 else { throw MonitorError.invalid("RGBA8 rounding exceeds declared bound") }
        }
        var unrelated = tools; unrelated.falseColorEnabled = true; unrelated.zebraEnabled = true; unrelated.zoom = 4
        _ = try MonitorImagePipeline.makeTools(signal: red, display: uniform(0), parameters: unrelated)
        let unchanged = try MonitorImagePipeline.sampleSignal(red, context: context)
        guard unchanged.rgb == redStats.rgb && unchanged.luma == redStats.luma && unchanged.waveform == redStats.waveform && unchanged.rgbWaveform == redStats.rgbWaveform && unchanged.chroma == redStats.chroma else { throw MonitorError.invalid("assists contaminated LUT-pre source statistics") }
        print("Monitor tools image checks passed: distinct zebra styles, ≥0/5/20/40/60/80/95/100, discrete legend colors, constant/edge peaking, RGBA order, nearest centers, histogram/wave positions and RGBA8 bound")
        func sample(_ format: OSType, y: UInt8, cb: UInt8 = 128, cr: UInt8 = 128, preset: MonitorPreset = .rec709) throws -> [UInt8] {
            var output: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 4, 4, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &output)
            guard status == kCVReturnSuccess, let buffer = output else { throw MonitorError.invalid("NV12 allocate") }
            CVPixelBufferLockBaseAddress(buffer, [])
            for row in 0..<4 { memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)), Int32(y), 4) }
            for row in 0..<2 {
                let p = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
                for x in stride(from: 0, to: 4, by: 2) { p[x] = cb; p[x+1] = cr }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferGammaLevelKey, NSNumber(value: 2.2), .shouldNotPropagate)
            let before = CVBufferCopyAttachments(buffer, .shouldPropagate) as NSDictionary?
            let privateBefore = CVBufferCopyAttachments(buffer, .shouldNotPropagate) as NSDictionary?
            func sourceBytes() -> [UInt8] {
                CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                var bytes: [UInt8] = []
                for plane in 0..<2 { for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    let address = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.advanced(by: row*CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)).assumingMemoryBound(to: UInt8.self)
                    bytes.append(contentsOf: UnsafeBufferPointer(start: address, count: 4))
                } }
                return bytes
            }
            let originalBytes = sourceBytes()
            let image = try MonitorImagePipeline.makeSignalImage(buffer, preset: preset)
            var bytes = [UInt8](repeating: 0, count: 4*4*4)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 4, height: 4, mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]; descriptor.storageMode = .shared
            guard let texture = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else { throw MonitorError.invalid("GPU check allocation") }
            context.render(image, to: texture, commandBuffer: command, bounds: CGRect(x: 0, y: 0, width: 4, height: 4), colorSpace: MonitorImagePipeline.signalSpace)
            command.commit(); command.waitUntilCompleted()
            guard command.status == .completed, command.gpuEndTime > command.gpuStartTime else { throw MonitorError.invalid("GPU command not executed successfully") }
            texture.getBytes(&bytes, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
            let gpuBytes = bytes
            context.render(image, toBitmap: &bytes, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 4, height: 4), format: .RGBA8, colorSpace: MonitorImagePipeline.signalSpace)
            guard zip(bytes, gpuBytes).allSatisfy({ abs(Int($0)-Int($1)) <= 1 }) else { throw MonitorError.invalid("bitmap sampling disagrees with GPU production output") }
            let after = CVBufferCopyAttachments(buffer, .shouldPropagate) as NSDictionary?
            guard before == after, privateBefore == CVBufferCopyAttachments(buffer, .shouldNotPropagate) as NSDictionary? else { throw MonitorError.invalid("source attachments mutated") }
            guard originalBytes == sourceBytes() else { throw MonitorError.invalid("source pixels mutated") }
            return Array(bytes.prefix(3))
        }
        func near(_ rgb: [UInt8], _ expected: [Double]) throws {
            guard zip(rgb, expected).allSatisfy({ abs(Double($0)-$1) <= 2 }) else { throw MonitorError.invalid("RGB \(rgb) expected \(expected); tolerance 2/255") }
        }
        for (format, black, white, gray) in [(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, UInt8(16), UInt8(235), UInt8(126)), (kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 0, 255, 128)] {
            try near(sample(format, y: black), [0,0,0])
            try near(sample(format, y: white), [255,255,255])
            let value = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? Double(gray-16)/219*255 : Double(gray)
            try near(sample(format, y: gray), [value,value,value])
        }
        // Independent published matrix coefficients; production conversion is performed by Core Image.
        try near(sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170), [173.10,81.39,38.65])
        try near(sample(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, y: 100, cb: 100, cr: 170), [166.14,85.59,48.04])
        let a = try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170)
        let b = try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170, preset: .rec601)
        try near(b, [164.85,74.60,41.33])
        guard a != b else { throw MonitorError.invalid("matrix selection has no effect") }
        let logMatrix = try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170, preset: .nLog)
        try near(logMatrix, [168.31,75.74,37.84])
        guard try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170, preset: .nRawNLog) == logMatrix,
              (try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, cb: 100, cr: 170, preset: .nRawSDR)) == a else {
            throw MonitorError.invalid("N-RAW monitoring preset did not follow selected HDMI SDR/N-Log tone")
        }
        do { _ = try sample(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 100, preset: .unknown); throw MonitorError.invalid("unknown accepted as measured input") }
        catch MonitorError.invalid(let reason) where reason == "请选择明确的输入预设" {}
        print("Monitor image checks passed: real Metal Core Image NV12 SDR/N-Log range/matrix/gray/color, generated neutral N-Log view, immutable source; tolerance 2/255")
    }
}
#endif
