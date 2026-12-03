#if (DEBUG && COLOR_VALIDATION) || COLOR_VALIDATION_CHECKS
import CoreImage
import CoreVideo
import Metal

final class ColorValidationGPU {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let context: CIContext

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice(), renderContext: CIContext? = nil) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        context = renderContext ?? CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: MonitorImagePipeline.signalSpace,
            .outputColorSpace: MonitorImagePipeline.signalSpace,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false
        ])
    }

    func readRGB(_ image: CIImage, at point: CGPoint) -> [Double] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else {
            return [Double.nan, Double.nan, Double.nan]
        }
        context.render(translatedPixel(image, at: point), to: texture, commandBuffer: command, bounds: Self.pixelBounds,
                       colorSpace: MonitorImagePipeline.signalSpace)
        guard complete(command) else { return [Double.nan, Double.nan, Double.nan] }
        var rgba = [Float16](repeating: 0, count: 4)
        texture.getBytes(&rgba, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return rgba.prefix(3).map { Double($0) }
    }

    func readBGRA8(_ image: CIImage, at point: CGPoint) -> [Double] {
        readBGRA8(translatedPixel(image, at: point), bounds: Self.pixelBounds, width: 1, height: 1, x: 0, y: 0)
    }

    func readDrawableReference(_ image: CIImage, at point: CGPoint, bounds: CGRect, width: Int, height: Int,
                               usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> [Double] {
        readBGRA8(image, bounds: bounds, width: width, height: height, x: Int(point.x), y: Int(point.y), usage: usage)
    }

    private func readBGRA8(_ image: CIImage, bounds: CGRect, width: Int, height: Int, x: Int, y: Int,
                           usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) -> [Double] {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = usage
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor), let command = queue.makeCommandBuffer() else {
            return [Double.nan, Double.nan, Double.nan]
        }
        context.render(image, to: texture, commandBuffer: command, bounds: bounds, colorSpace: MonitorImagePipeline.signalSpace)
        guard let storage = Self.encodeBGRA8Pixel(texture, into: command, x: x, y: y), complete(command) else {
            return [Double.nan, Double.nan, Double.nan]
        }
        return Self.decodeBGRA8Pixel(storage)
    }

    static func encodeBGRA8Pixel(_ texture: MTLTexture, into command: MTLCommandBuffer, x: Int, y: Int) -> MTLBuffer? {
        let rowBytes = 256
        guard texture.pixelFormat == .bgra8Unorm, x >= 0, x < texture.width, y >= 0, y < texture.height,
              let storage = texture.device.makeBuffer(length: rowBytes, options: .storageModeShared),
              let blit = command.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: storage, destinationOffset: 0,
                  destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes)
        blit.endEncoding()
        return storage
    }

    static func decodeBGRA8Pixel(_ storage: MTLBuffer) -> [Double] {
        let bytes = storage.contents().assumingMemoryBound(to: UInt8.self)
        return [bytes[2], bytes[1], bytes[0]].map { Double($0) / 255 }
    }

    static func rgb8Codes(_ rgb: [Double]) -> [Double] {
        rgb.map { $0.isFinite ? (min(1, max(0, $0)) * 255).rounded() : $0 }
    }

    static func drawableY(forCanvasY y: Int, height: Int) -> Int { height - 1 - y }

    private static let pixelBounds = CGRect(x: 0, y: 0, width: 1, height: 1)

    private func translatedPixel(_ image: CIImage, at point: CGPoint) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -floor(point.x), y: -floor(point.y)))
    }

    private func complete(_ command: MTLCommandBuffer) -> Bool {
        command.commit()
        command.waitUntilCompleted()
        return command.status == .completed
    }

    static func syntheticChecks(profile: ColorValidationProfile, lutURL: URL?) throws -> [ColorValidationReport.Check] {
        var checks = try rawPixelBufferChecks()
        guard let gpu = ColorValidationGPU() else {
            checks.append(.init(stage: "T3", name: "Metal device", status: .warn,
                                detail: "Metal is unavailable in this execution environment; run on the target Mac/iPhone before T3 acceptance"))
            return checks
        }
        checks += try pixelBufferChecks(profile: profile, gpu: gpu)
        if profile == .sdr {
            let fixture = drawableRasterFixture()
            let target = Self.rgb8Codes(gpu.readDrawableReference(
                fixture.image, at: fixture.target, bounds: fixture.bounds,
                width: Int(fixture.bounds.width), height: Int(fixture.bounds.height)))
            let adjacent = Self.rgb8Codes(gpu.readDrawableReference(
                fixture.image, at: fixture.adjacent, bounds: fixture.bounds,
                width: Int(fixture.bounds.width), height: Int(fixture.bounds.height)))
            checks.append(ColorValidationReport.compare(
                stage: "T3", name: "full-canvas asymmetric drawable coordinates",
                expected: fixture.expected, actual: target + adjacent, tolerance: 1,
                detail: "Two unequal neighboring pixels are rendered together, read from exact integer texture coordinates and compared in 8-bit codes"))
            let canvasRows = [
                Self.drawableY(forCanvasY: 0, height: 2),
                Self.drawableY(forCanvasY: 1, height: 2),
                Self.drawableY(forCanvasY: 0, height: 3),
                Self.drawableY(forCanvasY: 1, height: 3),
                Self.drawableY(forCanvasY: 2, height: 3)
            ]
            checks.append(ColorValidationReport.compare(
                stage: "T3", name: "canvas-to-drawable Y mapping",
                expected: [1, 0, 2, 1, 0], actual: canvasRows.map(Double.init), tolerance: 0,
                detail: "A14 hardware confirmed the texture row is height−1−canvasY for even, odd and edge rows"))
        }
        if profile == .nikon, let lutURL {
            let entry = MonitorLUTStore.nikonEntries[0]
            var lut = try CubeLUTParser.parse(MonitorLUTStore.read(lutURL), id: entry.id)
            lut.requiresNLog = true
            var parameters = MonitorParameters.Values()
            parameters.preset = .nLog
            parameters.nLogViewAssist = true
            parameters.lut = lut
            parameters.lutEnabled = true
            parameters.lutStrength = 100
            let source = MonitorImagePipeline.solid([0.23, 0.42, 0.67], extent: CGRect(x: 0, y: 0, width: 2, height: 2))
            let preview = try MonitorImagePipeline.makePreview(source, parameters: parameters,
                                                               pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
            let actual = gpu.readBGRA8(preview, at: .zero)
            checks.append(ColorValidationReport.compare(stage: "T2/T3", name: "production Nikon LUT once through BGRA8 Metal",
                                   expected: [0.06159897648, 0.623131925888, 0.871169734656],
                                   actual: actual, tolerance: 2.0 / 255,
                                   detail: "100% technical LUT bypasses generated view assist; one quantization at BGRA8 target"))
        }
        if profile == .sdr {
            for yCode in [UInt8(12), UInt8(240)] {
                let buffer = try makeNV12(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                          y: yCode, cb: 128, cr: 128)
                let image = try MonitorImagePipeline.makeSignalImage(buffer, preset: .rec709)
                let reference = ColorValidation.yuv([Double(yCode), 128, 128], videoRange: true, profile: .sdr)
                let label = yCode < 16 ? "superblack" : "superwhite"
                checks.append(ColorValidationReport.compare(stage: "T2", name: "\(label) float signal",
                    expected: reference, actual: gpu.readRGB(image, at: .zero), tolerance: 4.0 / 255,
                    detail: "RGBA16Float probe preserves the signal-space value before the normalized target"))
                checks.append(ColorValidationReport.compare(stage: "T3", name: "\(label) BGRA8 clamp",
                    expected: reference.map { min(1, max(0, $0)) }, actual: gpu.readBGRA8(image, at: .zero),
                    tolerance: 1.0 / 255, detail: "Normalized final target clamps out-of-range signal values"))
            }
        }
        return checks
    }

    private static func drawableRasterFixture() -> (
        image: CIImage, bounds: CGRect, target: CGPoint, adjacent: CGPoint, expected: [Double]
    ) {
        let pixels: [UInt8] = [
            11, 23, 37, 255,   71, 129, 203, 255,   17, 191, 83, 255,
            239, 31, 149, 255, 43, 211, 97, 255,    181, 59, 227, 255
        ]
        let bounds = CGRect(x: 0, y: 0, width: 3, height: 2)
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: 12, size: bounds.size,
                            format: .RGBA8, colorSpace: MonitorImagePipeline.signalSpace)
        return (image, bounds, CGPoint(x: 1, y: 0), CGPoint(x: 2, y: 0),
                [43, 211, 97, 181, 59, 227])
    }

    private static func rawPixelBufferChecks() throws -> [ColorValidationReport.Check] {
        let buffer = try makeNV12(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 81, cb: 90, cr: 240)
        let sample = ColorValidation.readNV12(buffer, x: 2, y: 2)
        let asymmetric = try makeAsymmetricNV12()
        let asymmetricSample = ColorValidation.readNV12(asymmetric, x: 2, y: 2)
        let info = MonitorImagePipeline.colorInfo(buffer)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) >= CVPixelBufferGetWidth(buffer)
            && CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) >= CVPixelBufferGetWidthOfPlane(buffer, 1) * 2
        return [
            .init(stage: "T1", name: "raw NV12 planes and stride",
                  status: sample?.codes == [81, 90, 240] && sample?.flat == true && stride ? .pass : .fail,
                  detail: "Read-only coordinates use plane-specific bytesPerRow; out-of-range coordinates are rejected",
                  expected: [81, 90, 240], actual: sample?.codes),
            .init(stage: "T1", name: "missing color attachments stay Unknown",
                  status: info.primaries == "未知" && info.transfer == "未知" && info.matrix == "未知" ? .pass : .fail,
                  detail: "Pixel format still independently identifies video range"),
            .init(stage: "T1", name: "invalid ROI rejected",
                  status: ColorValidation.readNV12(buffer, x: -1, y: 0) == nil
                    && ColorValidation.readNV12(buffer, x: 4, y: 0) == nil ? .pass : .fail,
                  detail: "No coordinate clamping or silent substitution"),
            .init(stage: "T1", name: "asymmetric NV12 plane coordinates",
                  status: asymmetricSample?.codes == [34, 62, 83] && asymmetricSample?.flat == false ? .pass : .fail,
                  detail: "Distinct rows and chroma cells catch row, stride and 4:2:0 coordinate errors",
                  expected: [34, 62, 83], actual: asymmetricSample?.codes)
        ]
    }

    private static func pixelBufferChecks(profile: ColorValidationProfile, gpu: ColorValidationGPU) throws -> [ColorValidationReport.Check] {
        var checks = [ColorValidationReport.Check]()
        for (videoRange, codes) in [(true, [81, 90, 240]), (false, [76, 85, 255])] {
            let format = videoRange ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let buffer = try makeNV12(format: format, y: UInt8(codes[0]), cb: UInt8(codes[1]), cr: UInt8(codes[2]))
            let expected = ColorValidation.yuv(codes.map(Double.init), videoRange: videoRange, profile: profile)
            let image = try MonitorImagePipeline.makeSignalImage(buffer, preset: profile.preset)
            let actual = gpu.readBGRA8(image, at: CGPoint(x: 2, y: 2))
            let rows = [CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)]
            checks.append(ColorValidationReport.compare(stage: "T1/T2/T3", name: videoRange ? "NV12 limited production path" : "NV12 full production path",
                                   expected: expected.map { min(1, max(0, $0)) }, actual: actual, tolerance: 4.0 / 255,
                                   detail: "Original row strides \(rows); production wrapper, Core Image YCbCr conversion, BGRA8 Metal"))
        }
        return checks
    }

    private static func makeNV12(format: OSType, y: UInt8, cb: UInt8, cr: UInt8) throws -> CVPixelBuffer {
        var output: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 4, 4, format, nil, &output)
        guard status == kCVReturnSuccess, let buffer = output,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw MonitorError.invalid("synthetic NV12 allocation failed")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, 0) {
            CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
                .assumingMemoryBound(to: UInt8.self).update(repeating: y, count: CVPixelBufferGetWidthOfPlane(buffer, 0))
        }
        for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1))
                .assumingMemoryBound(to: UInt8.self)
            for column in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
                base[column * 2] = cb
                base[column * 2 + 1] = cr
            }
        }
        return buffer
    }

    private static func makeAsymmetricNV12() throws -> CVPixelBuffer {
        let buffer = try makeNV12(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, y: 0, cb: 0, cr: 0)
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw MonitorError.invalid("asymmetric NV12 lock failed")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for row in 0..<4 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
                .advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
            for column in 0..<4 { base[column] = UInt8(row * 16 + column) }
        }
        for row in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
                .advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
            for column in 0..<2 {
                base[column * 2] = UInt8(40 + row * 20 + column * 2)
                base[column * 2 + 1] = UInt8(60 + row * 20 + column * 3)
            }
        }
        return buffer
    }
}

extension ColorValidation {
    static func readNV12(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (codes: [Double], flat: Bool)? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              x >= 0, y >= 0, x < CVPixelBufferGetWidth(buffer), y < CVPixelBufferGetHeight(buffer),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let yWidth = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let chromaX = x / 2, chromaY = y / 2
        guard x < yWidth, y < yHeight, chromaX < chromaWidth, chromaY < chromaHeight,
              yStride >= yWidth, chromaStride >= chromaWidth * 2 else { return nil }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let cbcrBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let yRow = yBase.advanced(by: y * yStride).assumingMemoryBound(to: UInt8.self)
        let chromaRow = cbcrBase.advanced(by: chromaY * chromaStride).assumingMemoryBound(to: UInt8.self)
        let cb = chromaRow[chromaX * 2], cr = chromaRow[chromaX * 2 + 1]
        let codes = [Double(yRow[x]), Double(cb), Double(cr)]
        let xRange = max(0, chromaX - 1)...min(chromaWidth - 1, chromaX + 1)
        let yRange = max(0, chromaY - 1)...min(chromaHeight - 1, chromaY + 1)
        let flat = yRange.allSatisfy { row in
            let base = cbcrBase.advanced(by: row * chromaStride).assumingMemoryBound(to: UInt8.self)
            return xRange.allSatisfy { column in base[column * 2] == cb && base[column * 2 + 1] == cr }
        }
        return (codes, flat)
    }
}
#endif
