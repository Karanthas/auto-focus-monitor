#if (DEBUG && COLOR_VALIDATION) || COLOR_VALIDATION_CHECKS
import Foundation

struct ColorValidationCapture {
    struct Request {
        let profile: ColorValidationProfile
        let notes: String
        let reference: [Double]?
        let started: Double
    }

    static let timeout: Double = 8
    private var pending: Request?
    private var claimed = false

    mutating func arm(_ request: Request) -> Bool {
        guard pending == nil else { return false }
        pending = request
        return true
    }

    mutating func claim(received: Double, now: @autoclosure () -> Double) -> Request? {
        guard let pending, !claimed, received >= pending.started, now() - pending.started < Self.timeout else { return nil }
        claimed = true
        return pending
    }

    mutating func expire(started: Double) -> Bool {
        guard !claimed, pending?.started == started else { return false }
        pending = nil
        return true
    }

    mutating func finish() {
        pending = nil
        claimed = false
    }

    #if COLOR_VALIDATION_CHECKS
    static func check() throws {
        var slot = ColorValidationCapture()
        let first = Request(profile: .sdr, notes: "", reference: nil, started: 10)
        let retry = Request(profile: .nikon, notes: "", reference: nil, started: 20)
        guard slot.claim(received: 10, now: 10) == nil, slot.arm(first), !slot.arm(retry),
              slot.claim(received: 9, now: 10) == nil, slot.claim(received: 18, now: 18) == nil,
              slot.expire(started: 10), slot.arm(retry), !slot.expire(started: 10),
              slot.claim(received: 20, now: 20)?.profile == .nikon,
              slot.claim(received: 21, now: 21) == nil, !slot.expire(started: 20) else {
            throw MonitorError.invalid("Color validation request age, expiry or single-frame admission failed")
        }
        slot.finish()
        guard slot.arm(first) else { throw MonitorError.invalid("Color validation did not release its slot") }
    }
    #endif
}
#endif

#if DEBUG && COLOR_VALIDATION && os(iOS)
import CoreImage
import CoreMedia
import Metal
import SwiftUI
import UIKit

final class ColorValidationLive: ObservableObject {
    @Published private(set) var report: ColorValidationReport?
    @Published private(set) var message = ""
    @Published private(set) var busy = false

    private let analysis = DispatchQueue(label: "seemo.color-validation", qos: .utility)
    private let lock = NSLock()
    private var capture = ColorValidationCapture()

    func synthesize(_ profile: ColorValidationProfile) {
        guard !busy else { return }
        busy = true
        report = nil
        message = "正在运行合成校验…"
        analysis.async {
            let result = Result { try ColorValidation.synthesize(profile: profile) }
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    func arm(_ profile: ColorValidationProfile, notes: String, reference: [Double]?) {
        guard !busy else { return }
        let request = ColorValidationCapture.Request(profile: profile, notes: notes, reference: reference,
                                                     started: ProcessInfo.processInfo.systemUptime)
        lock.lock()
        let armed = capture.arm(request)
        lock.unlock()
        guard armed else { return }
        busy = true
        report = nil
        message = "等待新的 SeeMo 画面…"
        DispatchQueue.main.asyncAfter(deadline: .now() + ColorValidationCapture.timeout) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let expired = self.capture.expire(started: request.started)
            self.lock.unlock()
            if expired {
                self.finish(.failure(MonitorError.invalid("8 秒内没有可取样的新画面。确认监看正在出图后重试。")))
            }
        }
    }

    // Called only after the normal render has been encoded. One armed frame adds one four-byte readback.
    func observe(_ frame: DecodedFrame, parameters: MonitorParameters.Values, signal: CIImage, preview: CIImage,
                 output: CIImage, canvas: CGRect, transform: CGAffineTransform, clip: CGRect, renderContext: CIContext, target: MTLTexture,
                 command: MTLCommandBuffer, toolFailure: String, isCurrent: @escaping () -> Bool) {
        lock.lock()
        let request = capture.claim(received: frame.stamp.received, now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()
        guard let request else { return }

        let x = target.width / 2
        let canvasY = target.height / 2
        // The display drawable is top-down. The Core Image canvas and the offscreen reference use canvas rows.
        let drawableY = ColorValidationGPU.drawableY(forCanvasY: canvasY, height: target.height)
        let canvasPoint = CGPoint(x: x, y: canvasY)
        let sourceCenter = CGPoint(x: canvasPoint.x + 0.5, y: canvasPoint.y + 0.5).applying(transform.inverted())
        guard let storage = ColorValidationGPU.encodeBGRA8Pixel(target, into: command, x: x, y: drawableY) else {
            complete(.failure(MonitorError.invalid("无法读取 BGRA8Unorm Metal 目标。")))
            return
        }
        let width = target.width, height = target.height
        let device = target.device
        let usage = target.usage, storageMode = target.storageMode
        let insideClip = clip.contains(CGPoint(x: canvasPoint.x + 0.5, y: canvasPoint.y + 0.5))
        command.addCompletedHandler { buffer in
            guard buffer.status == .completed, isCurrent() else {
                self.complete(.failure(MonitorError.invalid("取样期间输入已失效或 GPU 渲染失败。")))
                return
            }
            let drawableRGB = ColorValidationGPU.decodeBGRA8Pixel(storage)
            self.analysis.async {
                let result = Result {
                    try self.analyze(request, frame: frame, parameters: parameters, signal: signal, preview: preview,
                                     output: output, canvasPoint: canvasPoint, sourceCenter: sourceCenter,
                                     insideClip: insideClip, drawableRGB: drawableRGB, drawableY: drawableY,
                                     drawableWidth: width, drawableHeight: height,
                                     canvas: canvas, device: device, renderContext: renderContext,
                                     usage: usage, storageMode: storageMode, toolFailure: toolFailure)
                }
                self.complete(result)
            }
        }
    }

    private func complete(_ result: Result<ColorValidationReport, Error>) {
        lock.lock()
        capture.finish()
        lock.unlock()
        DispatchQueue.main.async { self.finish(result) }
    }

    private func finish(_ result: Result<ColorValidationReport, Error>) {
        busy = false
        switch result {
        case .success(let report):
            self.report = report
            message = ""
        case .failure(let error):
            message = error.localizedDescription
        }
    }

    private func analyze(_ request: ColorValidationCapture.Request, frame: DecodedFrame, parameters: MonitorParameters.Values,
                         signal: CIImage, preview: CIImage, output: CIImage, canvasPoint: CGPoint, sourceCenter: CGPoint,
                         insideClip: Bool, drawableRGB: [Double], drawableY: Int,
                         drawableWidth: Int, drawableHeight: Int, canvas: CGRect,
                         device: MTLDevice, renderContext: CIContext, usage: MTLTextureUsage, storageMode: MTLStorageMode,
                         toolFailure: String) throws -> ColorValidationReport {
        typealias Check = ColorValidationReport.Check
        guard let gpu = ColorValidationGPU(device: device), let matchingGPU = ColorValidationGPU(device: device, renderContext: renderContext) else {
            throw MonitorError.invalid("无法初始化独立 Metal 取样。")
        }
        let image = frame.image
        let format = CVPixelBufferGetPixelFormatType(image)
        let limited = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let nv12 = limited || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image)
        let planes = CVPixelBufferGetPlaneCount(image)
        var info = [
            "source": "SeeMo live / VideoToolbox", "source_notes": request.notes,
            "app_build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown",
            "gpu": device.name, "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "frame": String(frame.id), "epoch": String(frame.token.epoch), "revision": String(frame.token.revision),
            "reference_profile": request.profile.title, "profile_origin": "手动指定",
            "pixel_format": Self.fourCC(format), "decoded_size": "\(width)×\(height)", "plane_count": String(planes),
            "decoded_range": nv12 ? (limited ? "Limited (420v)" : "Full (420f)") : "Unknown",
            "decoded_depth": nv12 ? "8" : "Unknown", "decoded_chroma": nv12 ? "4:2:0" : "Unknown",
            "preview_preset": parameters.preset.rawValue, "preview_log_range_setting": parameters.nLogCodeRange.rawValue,
            "preview_view_assist": String(parameters.nLogViewAssist),
            "preview_lut": parameters.lutEnabled ? (parameters.lut?.title ?? parameters.lut?.id.uuidString ?? "Unknown") : "Off",
            "preview_lut_strength": String(parameters.lutStrength),
            "metal_target": "\(drawableWidth)×\(drawableHeight) BGRA8Unorm / non-sRGB / Rec.709 working tag",
            "metal_target_usage": String(usage.rawValue), "metal_target_storage_mode": String(storageMode.rawValue),
            "metal_pixel_texture": "\(Int(canvasPoint.x)), \(drawableY)",
            "metal_pixel_canvas": "\(Int(canvasPoint.x)), \(Int(canvasPoint.y))",
            "t3_reference": "full-canvas BGRA8Unorm / drawable Y reflected to canvas row / RGB8 codes"
        ]
        for index in 0..<planes {
            info["plane_\(index)"] = "\(CVPixelBufferGetWidthOfPlane(image, index))×\(CVPixelBufferGetHeightOfPlane(image, index)), stride \(CVPixelBufferGetBytesPerRowOfPlane(image, index))"
        }
        let tags: [(String, CFString, CFString)] = [
            ("primaries", kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries),
            ("transfer", kCVImageBufferTransferFunctionKey, kCMFormatDescriptionExtension_TransferFunction),
            ("matrix", kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix),
            ("chroma_top", kCVImageBufferChromaLocationTopFieldKey, kCMFormatDescriptionExtension_ChromaLocationTopField),
            ("chroma_bottom", kCVImageBufferChromaLocationBottomFieldKey, kCMFormatDescriptionExtension_ChromaLocationBottomField)
        ]
        func formatField(_ key: CFString) -> String {
            guard let value = CMFormatDescriptionGetExtension(frame.colorValidationFormat, extensionKey: key) else { return "Unknown" }
            return String(describing: value)
        }
        for (name, bufferKey, formatKey) in tags {
            info["decoded_\(name)"] = CVBufferCopyAttachment(image, bufferKey, nil).map { String(describing: $0) } ?? "Unknown"
            info["codec_\(name)"] = formatField(formatKey)
        }
        info["codec_full_range"] = formatField(kCMFormatDescriptionExtension_FullRangeVideo)
        info["codec_bits_per_component"] = formatField(kCMFormatDescriptionExtension_BitsPerComponent)
        info["codec"] = Self.fourCC(CMFormatDescriptionGetMediaSubType(frame.colorValidationFormat))
        let expectedTags: [String: CFString] = request.profile == .sdr
            ? ["primaries": kCVImageBufferColorPrimaries_ITU_R_709_2, "transfer": kCVImageBufferTransferFunction_ITU_R_709_2,
               "matrix": kCVImageBufferYCbCrMatrix_ITU_R_709_2]
            : ["primaries": kCVImageBufferColorPrimaries_ITU_R_2020, "matrix": kCVImageBufferYCbCrMatrix_ITU_R_2020]
        let matchingTags = expectedTags.allSatisfy { key, value in
            info["decoded_\(key)"] == value as String && info["codec_\(key)"] == value as String
        }
        // Run one matched reference after the production command completes, on a separate command queue.
        let reference = ColorValidationGPU.rgb8Codes(matchingGPU.readDrawableReference(output, at: canvasPoint, bounds: canvas,
                                                                                      width: drawableWidth, height: drawableHeight,
                                                                                      usage: usage))
        let actual = ColorValidationGPU.rgb8Codes(drawableRGB)
        var checks = [
            Check(stage: "T1", name: "原始附件与解码输出", status: nv12 && matchingTags && request.profile == .sdr ? .pass : .warn,
                  detail: "缺失或不同的标签保留原值。N-Log 曲线由测试人员指定；HDMI 源规格另行取证。"),
            ColorValidationReport.compare(stage: "T3", name: "正式 drawable 中心像素", expected: reference, actual: actual, tolerance: 1,
                                          detail: "同帧全尺寸 BGRA8 参考与 drawable 按对应行取样。RGB 为整数码值。")
        ]
        if !toolFailure.isEmpty {
            checks.append(Check(stage: "T2", name: "监看处理回退", status: .warn, detail: toolFailure))
        }
        if insideClip, signal.extent.contains(sourceCenter) {
            let point = CGPoint(x: floor(sourceCenter.x), y: floor(sourceCenter.y))
            let rawX = Int(point.x), rawY = height - 1 - Int(point.y)
            info["decoded_pixel_top_left"] = "\(rawX), \(rawY)"
            let signalRGB = gpu.readRGB(signal, at: point)
            let previewRGB = gpu.readRGB(preview, at: point)
            let raw = ColorValidation.readNV12(image, x: rawX, y: rawY)
            checks.append(Check(stage: "T1", name: "Y′/Cb/Cr 原始码值", status: raw == nil ? .warn : .pass,
                                detail: "使用原始平面及 stride；坐标对应 drawable 中心。", actual: raw?.codes))
            let profileMatches = parameters.preset == request.profile.preset
            if let raw, raw.flat, profileMatches {
                let rgb = ColorValidation.yuv(raw.codes, videoRange: limited, profile: request.profile)
                if rgb.allSatisfy({ (0...1).contains($0) }) {
                    checks.append(ColorValidationReport.compare(stage: "T2", name: "色度矩阵与范围展开", expected: rgb, actual: signalRGB,
                                                               tolerance: 2/255.0, detail: "仅对色度一致且在名义 RGB 范围内的样点比较。"))
                } else {
                    checks.append(Check(stage: "T2", name: "超出名义范围的转换", status: .warn, detail: "保留未裁切矩阵参考和实测值。", expected: rgb, actual: signalRGB))
                }
            } else {
                checks.append(Check(stage: "T2", name: "转换后信号 RGB", status: .warn,
                                    detail: "要求相同监看预设和邻近色度一致的 NV12 样点，才能独立比较矩阵。", actual: signalRGB))
            }
            let official = parameters.lutEnabled && parameters.lutStrength == 100 &&
                parameters.lut?.id == MonitorLUTStore.nikonEntries.first?.id
            if profileMatches && request.profile == .nikon && official, toolFailure.isEmpty {
                do {
                    let reference = try ColorValidation.nikonExpected(signalRGB)
                    info["nikon_technical_lut_sha256"] = ColorValidation.officialNikonSHA256
                    checks.append(ColorValidationReport.compare(stage: "T2", name: "官方技术 LUT 单次转换", expected: reference,
                                                               actual: previewRGB, tolerance: 2/255.0,
                                                               detail: "输入为转换后的 N-Log 信号，输出为 LUT 后 Rec.709 / BT.1886 码值。"))
                } catch {
                    checks.append(Check(stage: "T2", name: "官方技术 LUT 参考", status: .fail, detail: error.localizedDescription, actual: previewRGB))
                }
            } else if profileMatches && request.profile == .sdr && (!parameters.lutEnabled || parameters.lutStrength == 0) && toolFailure.isEmpty {
                checks.append(ColorValidationReport.compare(stage: "T2", name: "SDR 预览保持码值", expected: signalRGB,
                                                           actual: previewRGB, tolerance: 0))
            } else {
                checks.append(Check(stage: "T2", name: "预览或 LUT 后 RGB", status: .warn,
                                    detail: "现有监看预设或 LUT 与参考条件不匹配，记录实际数值。", actual: previewRGB))
            }
            checks.append(Check(stage: "HDMI", name: "独立数字源与解码码值", status: .warn,
                                detail: request.reference == nil ? "未提供独立参考码值。"
                                    : "码值已换算到解码格式。含压缩和采集误差；本轮未设合格容差。",
                                expected: request.reference, actual: raw?.codes))
        } else {
            checks.append(Check(stage: "T1/T2", name: "中心源像素", status: .warn,
                                detail: "最终像素落在视频画面外。请将已知色块放在画面中心后重试。"))
        }
        return ColorValidationReport(profile: request.profile, mode: "live", input: info, checks: checks)
    }

    private static func fourCC(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        return bytes.allSatisfy { (32...126).contains($0) } ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08x", value)
    }
}

private struct ReportShare: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ColorValidationScreen: View {
    @ObservedObject var validator: ColorValidationLive
    let returnToMonitor: () -> Void
    @State private var profile: ColorValidationProfile = .sdr
    @State private var notes = ""
    @State private var expected = ""
    @State private var exportError = ""
    @State private var share: Share?

    var body: some View {
        List {
            Section("校验") {
                Picker("参考配置", selection: $profile) {
                    ForEach(ColorValidationProfile.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Button("运行合成校验") { validator.synthesize(profile) }.disabled(validator.busy)
                TextField("相机 / 内录 / HDMI / 帧率 / 位深 / 色度 / 范围", text: $notes)
                TextField("已知色块 Y, Cb, Cr（可选，解码码值）", text: $expected)
                    .keyboardType(.numbersAndPunctuation)
                Button("返回监看并采样一帧") {
                    let text = expected.trimmingCharacters(in: .whitespacesAndNewlines)
                    let fields = text.split(separator: ",", omittingEmptySubsequences: false)
                    let codes = fields.compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    guard text.isEmpty || (fields.count == 3 && codes.count == 3 && codes.allSatisfy({ (0...255).contains($0) })) else {
                        exportError = "参考码值须为 3 个以逗号分隔的 0–255 整数。"
                        return
                    }
                    exportError = ""
                    validator.arm(profile, notes: String(notes.prefix(1000)), reference: text.isEmpty ? nil : codes.map(Double.init))
                    returnToMonitor()
                }.disabled(validator.busy)
                Text("重新打开此页查看采样结果。参考配置独立于监看预设。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if !validator.message.isEmpty || !exportError.isEmpty {
                Text(exportError.isEmpty ? validator.message : exportError)
            }
            if let report = validator.report {
                Section("结果 · \(report.profile.title)") {
                    Button("分享 JSON 和 CSV") {
                        do { share = Share(urls: try report.export()); exportError = "" }
                        catch { exportError = error.localizedDescription }
                    }
                    DisclosureGroup("采样环境与元数据") {
                        ForEach(report.input.keys.sorted(), id: \.self) { key in
                            Text("\(key)  \(report.input[key, default: "Unknown"])").font(.caption)
                        }
                    }
                    ForEach(Array(report.checks.enumerated()), id: \.offset) { _, check in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(check.status.rawValue.uppercased())  \(check.stage)  \(check.name)")
                            Text(check.detail).font(.caption).foregroundColor(.secondary)
                            if let expected = check.expected { Text("参考  \(formatted(expected))").font(.caption.monospacedDigit()) }
                            if let actual = check.actual { Text("实测  \(formatted(actual))").font(.caption.monospacedDigit()) }
                        }
                    }
                }
            }
        }
        .navigationTitle("数字色彩校验")
        .sheet(item: $share) { ReportShare(urls: $0.urls) }
    }

    private func formatted(_ values: [Double]) -> String {
        values.map { String(format: "%.5g", $0) }.joined(separator: ", ")
    }

    private struct Share: Identifiable { let id = UUID(); let urls: [URL] }
}
#endif
