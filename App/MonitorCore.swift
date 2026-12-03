import Foundation

enum MonitorPreset: String, CaseIterable {
    case unknown = "unknown", rec709 = "rec709", rec601 = "rec601"
    case nLog = "nLog", nRawSDR = "nRawSDR", nRawNLog = "nRawNLog"
    var isSDR: Bool { self == .rec709 || self == .rec601 || self == .nRawSDR }
    var isNLog: Bool { self == .nLog || self == .nRawNLog }
    var lumaCoefficients: [Double] { isNLog ? [0.2627, 0.6780, 0.0593] : MonitorStatistics.coefficients }
}
enum MonitorLogCodeRange: String, CaseIterable { case decoded, video, full }
enum MonitorError: Error { case invalid(String) }
extension MonitorError: LocalizedError {
    var errorDescription: String? { if case let .invalid(reason) = self { return reason }; return nil }
}

struct CubeLUT: Equatable {
    let id: UUID
    let title: String?
    let dimension: Int
    let rgba: Data // Immutable, shared by value; R varies fastest, then G, then B. Alpha is one.
    var requiresNLog = false
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}
enum CubeLUTParser {
    static let maxBytes = 16*1024*1024
    static func parse(_ data: Data, id: UUID = UUID()) throws -> CubeLUT {
        guard data.count <= maxBytes else { throw MonitorError.invalid("LUT 源文件超过16 MiB") }
        guard let text = String(data: data, encoding: .utf8) else { throw MonitorError.invalid("LUT 必须是有效 UTF-8 文本") }
        var dimension = 0, expected = 0, count = 0, lineNumber = 0
        var title: String?, commands = Set<String>(), rgba = Data()
        func invalid(_ reason: String) -> MonitorError { .invalid("第\(lineNumber)行：\(reason)") }
        // enumerateLines streams substrings: no array containing every source line or parsed table copy.
        var failure: Error?
        text.enumerateLines { raw, stop in
            lineNumber += 1
            do {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { return }
                // TITLE may contain #; all other lines allow a trailing comment.
                if line.hasPrefix("TITLE") {
                    guard count == 0, !commands.contains("TITLE"), line.hasPrefix("TITLE ") || line.hasPrefix("TITLE\t") else { throw invalid("TITLE 重复、位置或语法无效") }
                    let rest = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard rest.first == "\"", let end = rest.dropFirst().firstIndex(of: "\"") else { throw invalid("TITLE 必须使用一对双引号") }
                    let tail = rest[rest.index(after: end)...].trimmingCharacters(in: .whitespaces)
                    guard tail.isEmpty || tail.hasPrefix("#"), rest[..<end].utf8.count <= 1025 else { throw invalid("TITLE 过长或包含多余内容") }
                    title = String(rest[rest.index(after: rest.startIndex)..<end]); commands.insert("TITLE"); return
                }
                let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                let fields = content.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard let command = fields.first else { return }
                if ["LUT_3D_SIZE", "DOMAIN_MIN", "DOMAIN_MAX"].contains(String(command)) {
                    guard count == 0, commands.insert(String(command)).inserted else { throw invalid("指令重复或出现在数据之后") }
                    if command == "LUT_3D_SIZE" {
                        guard fields.count == 2, let n = Int(fields[1]), (2...65).contains(n) else { throw invalid("LUT_3D_SIZE 须为2至65的整数") }
                        let (square, a) = n.multipliedReportingOverflow(by: n), (cube, b) = square.multipliedReportingOverflow(by: n)
                        let (bytes, c) = cube.multipliedReportingOverflow(by: 4*MemoryLayout<Float>.size)
                        guard !a, !b, !c else { throw invalid("LUT 容量溢出") }
                        dimension = n; expected = cube; rgba.reserveCapacity(bytes)
                    } else {
                        let value = command == "DOMAIN_MIN" ? 0.0 : 1.0
                        guard fields.count == 4, fields.dropFirst().allSatisfy({ Double($0) == value }) else { throw invalid("只支持默认 DOMAIN_MIN 0 0 0 / DOMAIN_MAX 1 1 1") }
                    }
                    return
                }
                guard dimension != 0 else { throw invalid("须先提供 LUT_3D_SIZE；不支持1D、shaper或未知指令") }
                guard fields.count == 3, count < expected else { throw invalid("须恰好提供 N³ 行 RGB，不接受未知指令或多余数据") }
                for field in fields {
                    guard let number = Double(field), number.isFinite, (0...1).contains(number) else { throw invalid("RGB 须为[0,1]内有限数值") }
                    var value = Float(number)
                    withUnsafeBytes(of: &value) { rgba.append(contentsOf: $0) }
                }
                var alpha: Float = 1; withUnsafeBytes(of: &alpha) { rgba.append(contentsOf: $0) }; count += 1
            } catch { failure = error; stop = true }
        }
        if let failure { throw failure }
        guard dimension > 0, count == expected else { throw MonitorError.invalid("LUT 数据不完整：需要\(expected)行 RGB，实际\(count)行") }
        return CubeLUT(id: id, title: title, dimension: dimension, rgba: rgba)
    }
}

// Only metadata lives in the library. A selection is parsed on demand; the caller owns one current table.
struct MonitorLUTStore {
    struct Entry: Codable, Identifiable {
        let id: UUID; let name: String; let title: String?; let dimension: Int
        var isNikonNLog: Bool { MonitorLUTStore.nikonEntries.contains { $0.id == id } }
    }
    static let nikonEntries: [Entry] = [
        (1, "N-Log_BT2020_to_REC709_BT1886_size_33", "尼康技术转换 · Rec.709"),
        (2, "RED_FilmBias_Rec2020_N-Log_to_Rec709_BT1886", "RED Film Bias"),
        (3, "RED_FilmBiasBleachBypass_Rec2020_N-Log_to_Rec709_BT1886", "RED Film Bias Bleach Bypass"),
        (4, "RED_FilmBiasOffset_Rec2020_N-Log_to_Rec709_BT1886", "RED Film Bias Offset"),
        (5, "RED_Achromic_Rec2020_N-Log_to_Rec709_BT1886", "RED Achromic")
    ].map { (index: UInt8, filename: String, title: String) in
        let id = UUID(uuid: (0x8a, 0x51, 0xd2, 0xc7, 0xff, 0x67, 0x46, 0xfa, 0xa4, 0xb8, 0xa5, 0xc6, 0x5d, 0x52, 0x30, index))
        return Entry(id: id, name: filename + ".cube", title: title, dimension: 33)
    }
    static func loadNikon(_ entry: Entry, bundle: Bundle = .main) throws -> CubeLUT {
        let filename = (entry.name as NSString).deletingPathExtension
        guard let url = bundle.url(forResource: filename, withExtension: "cube", subdirectory: "3DLUT") else {
            throw MonitorError.invalid("内置 LUT 文件缺失")
        }
        var lut = try CubeLUTParser.parse(read(url), id: entry.id)
        lut.requiresNLog = true
        return lut
    }
    let root: URL
    static func documents() throws -> Self {
        Self(root: try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("LUTs", isDirectory: true))
    }
    func entries() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.compactMap { url in
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                      let data = try? Self.read(url, limit: 8192), let entry = try? JSONDecoder().decode(Entry.self, from: data),
                      id == entry.id, (2...65).contains(entry.dimension), entry.name.utf8.count <= 1024 else { return nil }
                return entry
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    static func read(_ url: URL, limit: Int = CubeLUTParser.maxBytes) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65536, limit+1-data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw MonitorError.invalid("LUT 源文件超过\(limit == CubeLUTParser.maxBytes ? "16 MiB" : "元数据上限")") }
        }
        return data
    }
    func load(_ entry: Entry) throws -> CubeLUT { try CubeLUTParser.parse(Self.read(root.appendingPathComponent(entry.id.uuidString+".cube")), id: entry.id) }
    func importFile(_ url: URL) throws -> (Entry, CubeLUT) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.pathExtension.lowercased() == "cube" else { throw MonitorError.invalid("请选择 .cube 文件") }
        let source = try Self.read(url), lut = try CubeLUTParser.parse(source)
        let name = url.lastPathComponent
        guard name.utf8.count <= 1024 else { throw MonitorError.invalid("文件名过长") }
        let entry = Entry(id: lut.id, name: name, title: lut.title, dimension: lut.dimension)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #if os(iOS)
        let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        guard let available, available >= Int64(source.count)+1024*1024 else { throw MonitorError.invalid("可用空间不足或无法查询；保留当前 LUT") }
        #else
        let attributes = try FileManager.default.attributesOfFileSystem(forPath: root.path)
        guard let available = attributes[.systemFreeSize] as? NSNumber, available.int64Value >= Int64(source.count)+1024*1024 else { throw MonitorError.invalid("可用空间不足") }
        #endif
        let own = root.appendingPathComponent(lut.id.uuidString+".cube"), meta = root.appendingPathComponent(lut.id.uuidString+".json")
        guard !FileManager.default.fileExists(atPath: own.path), !FileManager.default.fileExists(atPath: meta.path) else { throw MonitorError.invalid("唯一 LUT 文件名冲突；未覆盖任何文件") }
        let pending = root.appendingPathComponent(UUID().uuidString+".pending")
        var ownsCube = false
        do {
            try source.write(to: pending, options: .atomic)
            try FileManager.default.moveItem(at: pending, to: own); ownsCube = true
            try JSONEncoder().encode(entry).write(to: pending, options: .atomic)
            try FileManager.default.moveItem(at: pending, to: meta)
        } catch {
            // These UUID paths were created by this attempt only. Existing imports and external files survive.
            try? FileManager.default.removeItem(at: pending)
            if ownsCube { try? FileManager.default.removeItem(at: own) }
            throw error
        }
        return (entry, lut)
    }
}
enum MonitorPeakColor: String, CaseIterable {
    case red = "红", yellow = "黄", cyan = "青"
    var rgb: [Double] { switch self { case .red: return [1,0,0]; case .yellow: return [1,1,0]; case .cyan: return [0,1,1] } }
}
enum MonitorHistogramMode: String, CaseIterable { case luma = "亮度", rgb = "RGB" }
enum MonitorWaveformMode: String, CaseIterable { case luma = "亮度", rgbOverlay = "RGB叠加", rgbParade = "RGB分列" }
enum MonitorZebraStyle: String, CaseIterable { case fine = "细纹", wide = "宽纹" }
enum FalseColorScale {
    struct Band {
        let lower: Int; let upper: Int; let name: String; let hex: UInt32
        var rgb: [Double] { [Double((hex >> 16)&255)/255, Double((hex >> 8)&255)/255, Double(hex&255)/255] }
        var label: String { "\(lower)–\(upper)% · \(name)\(upper == 100 ? "（含100）" : "（不含上限）")" }
    }
    static let bands = [Band(lower: 0, upper: 5, name: "紫", hex: 0x7D5CFF), Band(lower: 5, upper: 20, name: "蓝", hex: 0x007AFF),
        Band(lower: 20, upper: 40, name: "青", hex: 0x00C7BE), Band(lower: 40, upper: 60, name: "绿", hex: 0x34C759),
        Band(lower: 60, upper: 80, name: "黄", hex: 0xFFD60A), Band(lower: 80, upper: 95, name: "橙", hex: 0xFF9F0A), Band(lower: 95, upper: 100, name: "红", hex: 0xFF453A)]
    static func band(_ luma: Double) -> Band { bands.last(where: { luma >= Double($0.lower)/100 }) ?? bands[0] }
}

struct MonitorSampleGrid {
    let width: Int; let height: Int
    init(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { throw MonitorError.invalid("采样源尺寸无效") }
        let scale = min(1, 256/Double(max(width, height)))
        self.width = max(1, Int((Double(width)*scale).rounded()))
        self.height = max(1, Int((Double(height)*scale).rounded()))
    }
    func sourcePixel(_ index: Int, sourceLength: Int, sampleLength: Int) -> Int {
        min(sourceLength-1, Int(floor((Double(index)+0.5)*Double(sourceLength)/Double(sampleLength))))
    }
}
struct MonitorStatistics {
    static let coefficients = [0.2126, 0.7152, 0.0722]
    static let quantizationBound = 0.5/255.0 // Sum of positive Y′ weights is one; RGBA8 rounding only.
    let width: Int; let height: Int
    let luma: [UInt32]; let rgb: [[UInt32]]; let waveform: [UInt32]; let rgbWaveform: [[UInt32]]; let chroma: [UInt32]
    var count: Int { width*height }
    static func bucket(_ y: Double) -> Int { min(255, max(0, Int(floor(y*256)))) }
    static func chromaIndex(red: Double, green: Double, blue: Double, coefficients c: [Double]) -> Int {
        guard c.count == 3, c[0] < 1, c[2] < 1 else { return 64*128+64 }
        let y = c[0]*red+c[1]*green+c[2]*blue
        let cb = (blue-y)/(2*(1-c[2])), cr = (red-y)/(2*(1-c[0]))
        let cbBin = min(127, max(0, Int(floor((cb+0.5)*128))))
        let crBin = min(127, max(0, Int(floor((cr+0.5)*128))))
        return crBin*128+cbBin
    }
    static func fresh(received: Double, sampled: Double, now: Double) -> Bool {
        received.isFinite && sampled.isFinite && now.isFinite && received <= sampled && sampled <= now && now-received < 1 && now-sampled < 1
    }
}
struct MonitorStatisticsSnapshot {
    let statistics: MonitorStatistics
    let epoch: UInt64; let revision: UInt64; let parameters: UInt64; let frameID: UInt64
    let received: Double; let sampled: Double; let published: Double
    let actualHz: Double
    var sourceAge: Double { max(0, ProcessInfo.processInfo.systemUptime-received) }
    var sampleAge: Double { max(0, ProcessInfo.processInfo.systemUptime-sampled) }
    var publicationAge: Double { max(0, ProcessInfo.processInfo.systemUptime-published) }
}
// Main-thread cadence, independent of GPU admission. Degradation never changes sample precision.
struct MonitorStatisticsCadence {
    private(set) var hz = 5
    private(set) var paused = false
    private var slow = 0
    private var lastOffer = -Double.infinity
    private var lastFrame: UInt64?
    mutating func admit(frame: UInt64, received: Double, now: Double) -> Bool {
        guard !paused, frame != lastFrame, MonitorStatistics.fresh(received: received, sampled: now, now: now), now-lastOffer >= 1/Double(hz) else { return false }
        lastOffer = now; lastFrame = frame; return true
    }
    mutating func completed(duration: Double, thermalPressure: Bool) {
        slow = thermalPressure || duration > 1/Double(hz) ? slow+1 : 0
        if slow >= 2 { if hz == 5 { hz = 2 } else { paused = true }; slow = 0 }
    }
    mutating func resume() { self = Self() }
}
struct MonitorPoint: Equatable { var x: Double; var y: Double; static let zero = MonitorPoint(x: 0, y: 0) }

struct MonitorParameters {
    struct Values: Equatable {
        var preset: MonitorPreset = .unknown
        var nLogViewAssist = true
        var nLogCodeRange: MonitorLogCodeRange = .decoded
        var lut: CubeLUT?
        var lutEnabled = false
        var lutStrength = 100.0
        var mirrored = false
        var centerGuide = false
        var zoom = 1.0
        var pan = MonitorPoint.zero
        var mask: MonitorAspect = .scope
        var guideAspect: MonitorAspect = .original
        var maskEnabled = false
        var safe90 = false
        var safe80 = false
        var quarterTurns = 0
        var peakStrength = 50.0
        var peakEnabled = false
        var peakColor: MonitorPeakColor = .cyan
        var zebraEnabled = false
        var zebraStyle: MonitorZebraStyle = .fine
        var falseColorEnabled = false
        var histogramEnabled = false
        var waveformEnabled = false
        var vectorscopeEnabled = false
        var hasActiveScopes: Bool { histogramEnabled || waveformEnabled || vectorscopeEnabled }
        var canApplyLUT: Bool {
            guard let lut else { return false }
            return !lut.requiresNLog || preset.isNLog
        }
        var histogramMode: MonitorHistogramMode = .luma
        var zebraThreshold = 95.0
        var chartOpacity = 0.88
        var waveformOpacity = 0.88
    }
    private(set) var values = Values()
    private(set) var version: UInt64 = 0
    init() {}
    static func validate(_ p: Values) throws {
        guard p.zoom.isFinite, (1...4).contains(p.zoom), p.pan.x.isFinite, p.pan.y.isFinite,
              (-1...1).contains(p.pan.x), (-1...1).contains(p.pan.y), (0...3).contains(p.quarterTurns),
              p.peakStrength.isFinite, (0...100).contains(p.peakStrength),
              p.lutStrength.isFinite, (0...100).contains(p.lutStrength),
              p.zebraThreshold.isFinite, (0...100).contains(p.zebraThreshold),
              p.chartOpacity.isFinite, (0.4...1).contains(p.chartOpacity),
              p.waveformOpacity.isFinite, (0.4...1).contains(p.waveformOpacity),
              !p.lutEnabled || p.lut != nil else { throw MonitorError.invalid("参数须为有效范围内的有限数值，应用 LUT 须先选择有效表") }
    }
    mutating func update(_ candidate: Values) throws {
        var candidate = candidate
        if candidate.preset != values.preset, candidate.preset.isSDR { candidate.lutEnabled = false }
        try Self.validate(candidate)
        guard candidate != values else { return }
        guard version < UInt64.max else { throw MonitorError.invalid("参数版本已达上限") }
        values = candidate; version += 1
    }
    mutating func restorePicture() throws {
        var p = values; p.zoom = 1; p.pan = .zero; try update(p)
    }
    mutating func disableAssists() throws {
        var p = values; p.zoom = 1; p.pan = .zero; p.maskEnabled = false; p.safe80 = false; p.safe90 = false
        p.peakEnabled = false; p.zebraEnabled = false; p.falseColorEnabled = false; p.histogramEnabled = false; p.waveformEnabled = false; p.vectorscopeEnabled = false
        p.centerGuide = false
        p.lutEnabled = false
        try update(p)
    }
}
enum MonitorAspect: String, CaseIterable {
    case original = "原始", wide = "16:9", cinema = "1.85:1", scope = "2.39:1"
    var ratio: Double? { switch self { case .original: return nil; case .wide: return 16/9; case .cinema: return 1.85; case .scope: return 2.39 } }
}
struct MonitorRect: Equatable {
    var x: Double; var y: Double; var width: Double; var height: Double
    var maxX: Double { x + width }; var maxY: Double { y + height }
    var valid: Bool { [x,y,width,height,maxX,maxY].allSatisfy(\.isFinite) && width > 0 && height > 0 && maxX > x && maxY > y }
    func contains(_ p: MonitorPoint) -> Bool { p.x.isFinite && p.y.isFinite && p.x >= x && p.x <= maxX && p.y >= y && p.y <= maxY }
}

enum MonitorAnchor: String, CaseIterable { case automatic, left, right }

struct MonitorDisplayLayout: Equatable {
    let video: MonitorRect
    let information: MonitorRect?
    init(width: Double, height: Double, aspect: Double, anchor: MonitorAnchor) throws {
        guard width.isFinite, height.isFinite, aspect.isFinite, width > 0, height > 0, aspect > 0 else {
            throw MonitorError.invalid("显示布局尺寸或画面比例无效")
        }
        let fittedWidth = min(width, height*aspect)
        let fittedHeight = min(height, width/aspect)
        guard fittedWidth.isFinite, fittedHeight.isFinite, fittedWidth > 0, fittedHeight > 0 else {
            throw MonitorError.invalid("显示布局不可计算")
        }
        if fittedWidth < width {
            let spare = width-fittedWidth
            let rightAnchored = anchor == .right
            let hasRail = spare >= 144
            let videoX = rightAnchored ? spare : anchor == .automatic && !hasRail ? spare/2 : 0
            video = MonitorRect(x: videoX, y: 0, width: fittedWidth, height: fittedHeight)
            information = hasRail ? MonitorRect(x: rightAnchored ? 0 : fittedWidth, y: 0, width: spare, height: height) : nil
        } else {
            let spare = height-fittedHeight
            video = MonitorRect(x: 0, y: 0, width: fittedWidth, height: fittedHeight)
            information = spare >= 44 ? MonitorRect(x: 0, y: fittedHeight, width: width, height: spare) : nil
        }
    }
}

// Source coordinates are Core Image pixels (bottom-left). Viewport coordinates are UI points (top-left).
struct MonitorGeometry: Equatable {
    let source: MonitorRect
    let viewport: MonitorRect
    let safeBounds: MonitorRect
    let window: MonitorRect
    let screen: MonitorRect
    let turns: Int
    let mirrored: Bool
    let scale: Double
    let orientedWidth: Double
    let orientedHeight: Double
    init(source: MonitorRect, viewport: MonitorRect, safeBounds: MonitorRect, parameters p: MonitorParameters.Values) throws {
        try MonitorParameters.validate(p)
        guard source.valid, viewport.valid, safeBounds.valid,
              viewport.contains(MonitorPoint(x: safeBounds.x, y: safeBounds.y)), viewport.contains(MonitorPoint(x: safeBounds.maxX, y: safeBounds.maxY)) else { throw MonitorError.invalid("源图或视口尺寸无效") }
        self.source = source; self.viewport = viewport; self.safeBounds = safeBounds; turns = p.quarterTurns; mirrored = p.mirrored
        let w = p.quarterTurns % 2 == 0 ? source.width : source.height
        let h = p.quarterTurns % 2 == 0 ? source.height : source.width
        orientedWidth = w; orientedHeight = h
        let ww = w/p.zoom, wh = h/p.zoom
        window = MonitorRect(x: (w-ww)/2 + p.pan.x*(w-ww)/2, y: (h-wh)/2 + p.pan.y*(h-wh)/2, width: ww, height: wh)
        scale = min(viewport.width/w, viewport.height/h)*p.zoom
        guard scale.isFinite, scale > 0, (1/scale).isFinite else { throw MonitorError.invalid("变换不可逆") }
        screen = MonitorRect(x: viewport.x + (viewport.width-ww*scale)/2, y: viewport.y + (viewport.height-wh*scale)/2, width: ww*scale, height: wh*scale)
        guard window.valid, screen.valid else { throw MonitorError.invalid("派生显示窗口无效") }
    }
    private func oriented(_ p: MonitorPoint) -> MonitorPoint {
        let x = p.x-source.x, y = source.maxY-p.y
        switch turns { case 1: return MonitorPoint(x: source.height-y, y: x)
        case 2: return MonitorPoint(x: source.width-x, y: source.height-y)
        case 3: return MonitorPoint(x: y, y: source.width-x)
        default: return MonitorPoint(x: x, y: y) }
    }
    private func displayed(_ p: MonitorPoint) -> MonitorPoint {
        let q = oriented(p)
        return mirrored ? MonitorPoint(x: orientedWidth-q.x, y: q.y) : q
    }
    // Unclipped projection is also used to derive the exact rendering affine transform.
    func project(_ p: MonitorPoint) -> MonitorPoint {
        let q = displayed(p); return MonitorPoint(x: screen.x+(q.x-window.x)*scale, y: screen.y+(q.y-window.y)*scale)
    }
    func sourceToScreen(_ p: MonitorPoint) -> MonitorPoint? {
        guard source.contains(p), window.contains(displayed(p)) else { return nil }; return project(p)
    }
    func screenToSource(_ p: MonitorPoint) -> MonitorPoint? {
        guard safeBounds.contains(p), screen.contains(p) else { return nil }
        var x = (p.x-screen.x)/scale+window.x
        let y = (p.y-screen.y)/scale+window.y
        if mirrored { x = orientedWidth-x }
        let q: MonitorPoint
        switch turns { case 1: q = MonitorPoint(x: y, y: source.height-x)
        case 2: q = MonitorPoint(x: source.width-x, y: source.height-y)
        case 3: q = MonitorPoint(x: source.width-y, y: x)
        default: q = MonitorPoint(x: x, y: y) }
        let result = MonitorPoint(x: source.x+q.x, y: source.maxY-q.y)
        return source.contains(result) ? result : nil
    }
    func guide(aspect: MonitorAspect, fraction: Double = 1) throws -> MonitorRect {
        guard fraction.isFinite, fraction > 0, fraction <= 1 else { throw MonitorError.invalid("安全框比例须大于0且不超过100%") }
        var w = orientedWidth, h = orientedHeight
        if let ratio = aspect.ratio { if w/h > ratio { w = h*ratio } else { h = w/ratio } }
        let result = MonitorRect(x: screen.x+((orientedWidth-w*fraction)/2-window.x)*scale,
                                 y: screen.y+((orientedHeight-h*fraction)/2-window.y)*scale, width: w*fraction*scale, height: h*fraction*scale)
        guard result.valid else { throw MonitorError.invalid("安全框派生尺寸无效") }; return result
    }
}
struct MonitorGeometryState {
    private(set) var geometry: MonitorGeometry?
    private(set) var version: UInt64 = 0
    init() {}
    mutating func update(source: MonitorRect, viewport: MonitorRect, safeBounds: MonitorRect, parameters: MonitorParameters.Values) throws {
        let candidate = try MonitorGeometry(source: source, viewport: viewport, safeBounds: safeBounds, parameters: parameters)
        guard version < UInt64.max else { throw MonitorError.invalid("几何版本已达上限") }
        geometry = candidate; version += 1
    }
}

struct MonitorColorInfo: Equatable {
    var primaries: String
    var transfer: String
    var matrix: String
    var range: String
    var pixelFormat: String
    var description: String { "色域：\(primaries)（元数据）\n传递函数：\(transfer)（元数据）\n矩阵：\(matrix)（元数据）\n范围：\(range)（解码格式 \(pixelFormat)）\n原 HDMI 位深 / Log：未知" }
}

struct MonitorConnectionReadout: Equatable {
    struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        var id: String { label }

        init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    var resolution: String?
    var frameRate: String?
    var decodeRate: String?
    var displayRate: String?
    var codec: String?
    var signalSource: String?
    var signalValid: Bool?
    var diagnostics: [Row] = [
        .init(label: "输入规格来源", value: "未知；等待 SDK 参数"),
        .init(label: "原始位深 / 色彩 / PTS 单位", value: "未知"),
        .init(label: "相机设置", value: "须现场记录")
    ]
}

enum MonitorFreshness {
    static func source(received: Double, now: Double) -> Bool {
        received.isFinite && now.isFinite && now >= received && now-received < 2
    }
    static func completed(received: Double, submitted: Double, completed: Double, now: Double) -> Bool {
        source(received: received, now: now) && submitted.isFinite && completed.isFinite &&
            received <= submitted && submitted <= completed && completed <= now && now-completed < 2
    }
}

// One running job survives invalidation only to release its resources; pending is always replaceable.
final class MonitorWorkGate<Payload> {
    struct Identity: Equatable { let epoch: UInt64; let revision: UInt64; let parameters: UInt64 }
    struct Ticket: Equatable { let identity: Identity; let generation: UInt64; let frameID: UInt64; let jobID: UInt64 }
    struct Work { let ticket: Ticket; let payload: Payload }
    private let lock = NSLock()
    private var identity: Identity?
    private var active = false
    private var busy: Ticket?
    private var latest: Work?
    private var next: UInt64 = 0
    private var generation: UInt64 = 0
    private var replaced: UInt64 = 0
    private var highWater = 0
    func configure(_ next: Identity, active: Bool) {
        lock.lock(); defer { lock.unlock() }
        if identity != next || self.active != active {
            latest = nil
            guard generation < UInt64.max else { self.active = false; identity = nil; return }
            generation += 1
        }
        identity = next; self.active = active
    }
    func offer(_ payload: Payload, frameID: UInt64) -> Work? {
        lock.lock(); defer { lock.unlock() }
        guard active, let identity else { return nil }
        guard next < UInt64.max else { return nil }
        next += 1
        let work = Work(ticket: Ticket(identity: identity, generation: generation, frameID: frameID, jobID: next), payload: payload)
        if busy != nil {
            if latest != nil { replaced &+= 1 }; latest = work; highWater = max(highWater, 2); return nil
        }
        busy = work.ticket; highWater = max(highWater, 1); return work
    }
    func accepts(_ ticket: Ticket) -> Bool {
        lock.lock(); defer { lock.unlock() }; return active && identity == ticket.identity && generation == ticket.generation
    }
    func finish(_ ticket: Ticket) -> Work? {
        lock.lock(); defer { lock.unlock() }
        guard busy == ticket else { return nil }
        busy = nil
        guard active, let work = latest, work.ticket.identity == identity, work.ticket.generation == generation else { latest = nil; return nil }
        latest = nil; busy = work.ticket; return work
    }
    var counters: (replaced: UInt64, highWater: Int) { lock.lock(); defer { lock.unlock() }; return (replaced, highWater) }
}
#if MONITOR_CHECKS
@main enum MonitorChecks {
    static func main() throws {
        func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try condition() else { throw MonitorError.invalid(message) }
        }
        let identityText = "TITLE \"Identity\"\nLUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n"
        let identityLUT = try CubeLUTParser.parse(Data(identityText.utf8))
        try check(identityLUT.dimension == 2 && identityLUT.rgba.count == 8*4*MemoryLayout<Float>.size, "2-cube RGBA capacity/order invalid")
        let cubeValues = identityLUT.rgba.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try check(cubeValues == [0,0,0,1, 1,0,0,1, 0,1,0,1, 1,1,0,1, 0,0,1,1, 1,0,1,1, 0,1,1,1, 1,1,1,1], "R-fast cube order or opaque alpha changed")
        func rejectCube(_ data: Data) throws {
            var rejected = false; do { _ = try CubeLUTParser.parse(data) } catch { rejected = true }
            try check(rejected, "invalid cube accepted: \(String(decoding: data.prefix(80), as: UTF8.self))")
        }
        let rows = identityText.components(separatedBy: "LUT_3D_SIZE 2\n")[1]
        for invalid in ["LUT_3D_SIZE 1\n", "LUT_3D_SIZE 66\n", "LUT_3D_SIZE 999999999999999999999\n",
            "LUT_3D_SIZE 2\nLUT_3D_SIZE 2\n"+rows, "DOMAIN_MIN 0 0 0\nDOMAIN_MIN 0 0 0\nLUT_3D_SIZE 2\n"+rows,
            "DOMAIN_MAX 1 1 1\nDOMAIN_MAX 1 1 1\nLUT_3D_SIZE 2\n"+rows, "TITLE \"a\"\n"+identityText,
            "DOMAIN_MIN -1 0 0\nLUT_3D_SIZE 2\n"+rows, "DOMAIN_MAX 2 1 1\nLUT_3D_SIZE 2\n"+rows,
            "LUT_1D_SIZE 2\n"+identityText, "LUT_3D_SIZE 2\nSHAPER 2\n"+rows,
            identityText+"UNKNOWN 1 2\n", identityText+"0 0 0\n", "LUT_3D_SIZE 2\n0 0 0\n",
            "LUT_3D_SIZE 2\n0 0\n", "LUT_3D_SIZE 2\n0 0 0 1\n", "TITLE a\n"+identityText,
            "LUT_3D_SIZE 2\nNaN 0 0\n", "LUT_3D_SIZE 2\nInf 0 0\n", "LUT_3D_SIZE 2\n1e999 0 0\n",
            "LUT_3D_SIZE 2\n-0.1 0 0\n", "LUT_3D_SIZE 2\n1.1 0 0\n"] { try rejectCube(Data(invalid.utf8)) }
        try rejectCube(Data([0xff,0xfe])); try rejectCube(Data(repeating: 32, count: CubeLUTParser.maxBytes+1))
        let commented = try CubeLUTParser.parse(Data(("# comment\n\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n"+identityText.replacingOccurrences(of: "0 0 0\n", with: "0 0 0 # black\n")).utf8))
        try check(commented.dimension == 2 && commented.title == "Identity", "legal comments/default domain rejected")
        let largest = try CubeLUTParser.parse(Data(("LUT_3D_SIZE 65\n"+String(repeating: "0 0 0\n", count: 65*65*65)).utf8))
        try check(largest.rgba.count == 65*65*65*16, "65 cube boundary rejected")
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("seemo-lut-check-"+UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) } // Only this check's own generated tiny fixtures.
        let external = temporary.appendingPathComponent("original.cube"), library = MonitorLUTStore(root: temporary.appendingPathComponent("LUTs"))
        try Data(identityText.utf8).write(to: external)
        try check(try library.entries().isEmpty, "empty LUT library invalid")
        let imported = try library.importFile(external)
        let own = library.root.appendingPathComponent(imported.0.id.uuidString+".cube")
        let originalBytes = try Data(contentsOf: external), ownBytes = try Data(contentsOf: own)
        try check(originalBytes == Data(identityText.utf8) && ownBytes == originalBytes, "atomic import changed original or own bytes")
        let listed = try library.entries(), loaded = try library.load(imported.0)
        try check(listed.count == 1 && loaded.rgba == identityLUT.rgba, "persisted metadata/on-demand load failed")
        let duplicate = try library.importFile(external)
        try check(duplicate.0.id != imported.0.id && (try library.entries()).count == 2, "same filename overwrote prior import")
        try Data("bad".utf8).write(to: external)
        var rejectedImport = false; do { _ = try library.importFile(external) } catch { rejectedImport = true }
        try check(rejectedImport && (try Data(contentsOf: own)) == ownBytes && (try library.entries()).count == 2, "invalid import damaged previous files")
        let blocker = temporary.appendingPathComponent("not-directory"); try Data([1]).write(to: blocker)
        var rejectedWrite = false; do { _ = try MonitorLUTStore(root: blocker).importFile(own) } catch { rejectedWrite = true }
        try check(rejectedWrite && (try Data(contentsOf: own)) == ownBytes, "write failure damaged old selection")
        try Data("broken".utf8).write(to: own)
        var rejectedLoad = false; do { _ = try library.load(imported.0) } catch { rejectedLoad = true }
        try check(rejectedLoad && loaded.rgba == identityLUT.rgba, "bad stored file changed cached current LUT")
        let oversized = temporary.appendingPathComponent("limit.cube")
        let handle = FileHandle(forWritingAtPath: { FileManager.default.createFile(atPath: oversized.path, contents: nil); return oversized.path }())!
        try handle.truncate(atOffset: UInt64(CubeLUTParser.maxBytes+1)); try handle.close()
        var rejectedSize = false; do { _ = try MonitorLUTStore.read(oversized) } catch { rejectedSize = true }
        try check(rejectedSize, "bounded file read accepted 16MiB+1")
        print("LUT core checks passed: UTF8 subset, 2/65, invalid commands/numbers/counts, R-fast alpha, bounded read, unique atomic storage and failure preservation")
        var parameters = MonitorParameters()
        let old = parameters
        try check(MonitorPreset.allCases.map(\.rawValue) == ["unknown", "rec709", "rec601", "nLog", "nRawSDR", "nRawNLog"], "monitor preset persistence values changed")
        try check(!MonitorPreset.rec709.isNLog && !MonitorPreset.nRawSDR.isNLog && MonitorPreset.nLog.isNLog && MonitorPreset.nRawNLog.isNLog,
                  "N-Log preset classification invalid")
        try check(MonitorPreset.rec709.lumaCoefficients == MonitorStatistics.coefficients && MonitorPreset.nLog.lumaCoefficients == [0.2627, 0.6780, 0.0593] &&
                  old.values.nLogViewAssist && old.values.nLogCodeRange == .decoded, "N-Log luma/default controls invalid")
        let invalidEdits: [(inout MonitorParameters.Values) -> Void] = [
            { $0.zoom = .nan }, { $0.zoom = .infinity }, { $0.zoom = 0.9 }, { $0.zoom = 4.1 },
            { $0.pan.x = .nan }, { $0.pan.y = .infinity }, { $0.pan.x = 1.01 }, { $0.pan.y = -1.01 },
            { $0.quarterTurns = 4 }, { $0.peakStrength = -1 }, { $0.peakStrength = .nan },
            { $0.lutStrength = -1 }, { $0.lutStrength = 101 }, { $0.lutStrength = .nan },
            { $0.zebraThreshold = 101 }, { $0.zebraThreshold = .infinity },
            { $0.chartOpacity = 0.39 }, { $0.chartOpacity = 1.01 }, { $0.chartOpacity = .nan },
            { $0.waveformOpacity = 0.39 }, { $0.waveformOpacity = 1.01 }, { $0.waveformOpacity = .nan }, { $0.lutEnabled = true }
        ]
        for edit in invalidEdits {
            var invalid = old.values; edit(&invalid)
            do { try parameters.update(invalid) } catch {}
            try check(parameters.values == old.values && parameters.version == old.version, "invalid candidate changed previous configuration/version")
        }
        let source = MonitorRect(x: 13, y: -9, width: 1920, height: 1080)
        let viewport = MonitorRect(x: 10, y: 20, width: 844, height: 390)
        let safe = MonitorRect(x: 26, y: 36, width: 812, height: 358)
        var store = MonitorGeometryState()
        try store.update(source: source, viewport: viewport, safeBounds: safe, parameters: old.values)
        let initial = store.version, previous = store.geometry!.screen
        for fraction in [Double.nan, .infinity, 0, -0.1, 1.01] {
            var rejected = false
            do { _ = try store.geometry!.guide(aspect: .wide, fraction: fraction) } catch { rejected = true }
            try check(rejected, "nonfinite or out-of-range safe guide accepted")
        }
        for size in [0.0, -1, .nan, .infinity, Double.leastNonzeroMagnitude] {
            do { try store.update(source: MonitorRect(x: 0, y: 0, width: size, height: 1080), viewport: viewport, safeBounds: safe, parameters: old.values) } catch {}
            try check(store.version == initial && store.geometry!.screen == previous, "invalid source geometry changed valid snapshot")
            do { try store.update(source: source, viewport: MonitorRect(x: 0, y: 0, width: 844, height: size), safeBounds: safe, parameters: old.values) } catch {}
            try check(store.version == initial, "invalid viewport advanced geometry version")
        }
        for turn in 0...3 { for zoom in [1.0, 2, 4] { for pan in [-1.0, 0, 1] {
            var p = old.values; p.quarterTurns = turn; p.zoom = zoom; p.pan = MonitorPoint(x: pan, y: -pan)
            let g = try MonitorGeometry(source: source, viewport: viewport, safeBounds: safe, parameters: p)
            for fx in [0.25,0.5,0.75] { for fy in [0.25,0.5,0.75] {
                let point = MonitorPoint(x: g.screen.x+g.screen.width*fx, y: g.screen.y+g.screen.height*fy)
                guard let sourcePoint = g.screenToSource(point), let back = g.sourceToScreen(sourcePoint) else { throw MonitorError.invalid("valid round trip rejected") }
                try check(abs(back.x-point.x)/g.scale <= 1e-6 && abs(back.y-point.y)/g.scale <= 1e-6, "round trip exceeds 1e-6 source pixels")
            } }
            try check(g.screenToSource(MonitorPoint(x: safe.x-1, y: safe.y)) == nil, "outside safe area accepted")
            try check(g.screenToSource(MonitorPoint(x: viewport.x, y: viewport.y)) == nil, "letterbox/notch accepted")
            try check(g.sourceToScreen(MonitorPoint(x: source.x-1, y: source.y)) == nil, "outside source accepted")
            p.safe80 = true; p.safe90 = true; p.maskEnabled = true; p.mask = .scope
            let same = try MonitorGeometry(source: source, viewport: viewport, safeBounds: safe, parameters: p)
            try check(g.window == same.window && g.screen == same.screen, "safe frames or mask changed source domain")
        } } }
        var mirrored = old.values; mirrored.mirrored = true
        let mirrorGeometry = try MonitorGeometry(source: source, viewport: viewport, safeBounds: safe, parameters: mirrored)
        let left = MonitorPoint(x: source.x+source.width*0.2, y: source.y+source.height*0.4)
        let right = MonitorPoint(x: source.maxX-source.width*0.2, y: left.y)
        guard let leftScreen = mirrorGeometry.sourceToScreen(left), let rightScreen = mirrorGeometry.sourceToScreen(right),
              let leftRoundTrip = mirrorGeometry.screenToSource(leftScreen) else { throw MonitorError.invalid("mirror mapping rejected valid point") }
        try check(abs((leftScreen.x+rightScreen.x)-(mirrorGeometry.screen.x+mirrorGeometry.screen.maxX)) <= 1e-6 &&
                  abs(leftRoundTrip.x-left.x) <= 1e-6 && abs(leftRoundTrip.y-left.y) <= 1e-6, "mirror projection or inverse is inconsistent")
        let balanced = try MonitorDisplayLayout(width: 844, height: 390, aspect: 16/9, anchor: .automatic)
        guard let rightRail = balanced.information else { throw MonitorError.invalid("16:9 layout did not produce viable information rail") }
        try check(balanced.video.x == 0 && balanced.video.height == 390 && rightRail.x == balanced.video.maxX && rightRail.width >= 144 && rightRail.maxX == 844, "automatic 16:9 layout is not intact left-anchored fit")
        let rightLayout = try MonitorDisplayLayout(width: 844, height: 390, aspect: 16/9, anchor: .right)
        guard let leftRail = rightLayout.information else { throw MonitorError.invalid("right anchor lost viable information rail") }
        try check(rightLayout.video.x == leftRail.width && leftRail.x == 0 && rightLayout.video.width == balanced.video.width && rightLayout.video.height == balanced.video.height, "right anchor is not horizontal mirror of left anchor")
        let wide = try MonitorDisplayLayout(width: 844, height: 430, aspect: 2.39, anchor: .left)
        guard let lowerBand = wide.information else { throw MonitorError.invalid("wide layout did not use viable lower information band") }
        try check(wide.video.width == 844 && lowerBand.y == wide.video.maxY && lowerBand.height >= 44 && lowerBand.maxY == 430, "wide lower information band overlaps or leaves unused space")
        let tight = try MonitorDisplayLayout(width: 800, height: 390, aspect: 16/9, anchor: .left)
        try check(tight.information == nil && abs(tight.video.width-390*16/9) < 1e-9, "undersized spare area should not become an information rail")
        let tightAuto = try MonitorDisplayLayout(width: 800, height: 390, aspect: 16/9, anchor: .automatic)
        try check(tightAuto.information == nil && abs(tightAuto.video.x-(800-tight.video.width)/2) < 1e-9,
                  "automatic layout should center narrow unused side space")
        let phoneFit = try MonitorDisplayLayout(width: 745, height: 272, aspect: 16/9, anchor: .automatic)
        try check(phoneFit.video.height == 272 && phoneFit.video.y == 0 && phoneFit.information?.x == phoneFit.video.maxX,
                  "information rail should occupy only the spare space of the full phone fit")
        let invalidLayouts: [(Double, Double, Double)] = [(.nan, 390, 16/9), (844, .infinity, 16/9), (844, 390, 0), (844, 390, -1)]
        for invalid in invalidLayouts {
            var rejected = false
            do { _ = try MonitorDisplayLayout(width: invalid.0, height: invalid.1, aspect: invalid.2, anchor: .automatic) } catch { rejected = true }
            try check(rejected, "invalid display layout input accepted")
        }
        var selected = old.values; selected.zoom = 4; selected.pan = MonitorPoint(x: 1, y: -1); selected.maskEnabled = true; selected.safe80 = true
        selected.mirrored = true; selected.centerGuide = true; selected.zebraStyle = .wide; selected.lutStrength = 37
        selected.lut = identityLUT; selected.lutEnabled = true; selected.falseColorEnabled = true; selected.zebraThreshold = 73
        selected.histogramEnabled = true; selected.waveformEnabled = true; selected.peakEnabled = true; selected.zebraEnabled = true
        try parameters.update(selected)
        var normal = parameters.values; normal.falseColorEnabled = false; try parameters.update(normal)
        try check(parameters.values.lutEnabled && parameters.values.lut == identityLUT && parameters.values.zebraEnabled && parameters.values.zoom == 4, "normal picture must only turn off false color")
        try parameters.update(selected); try parameters.restorePicture()
        try check(parameters.values.zoom == 1 && parameters.values.pan == .zero && parameters.values.safe80 && parameters.values.lutEnabled && parameters.values.falseColorEnabled && parameters.values.mirrored && parameters.values.centerGuide, "restore picture lost tool parameters or base display state")
        let version = parameters.version; try parameters.disableAssists()
        let cleared = parameters.values
        try check(parameters.version == version+1 && !cleared.maskEnabled && !cleared.safe80 && cleared.mask == selected.mask && !cleared.lutEnabled && cleared.lut == identityLUT && !cleared.peakEnabled && !cleared.zebraEnabled && !cleared.falseColorEnabled && !cleared.histogramEnabled && !cleared.waveformEnabled && !cleared.centerGuide && cleared.zebraThreshold == 73 && cleared.zebraStyle == .wide && cleared.lutStrength == 37 && cleared.mirrored, "disable assists must be atomic and preserve parameters/LUT/base display")
        for preset in [MonitorPreset.rec709, .rec601, .nRawSDR] {
            var log = parameters.values; log.preset = .nLog; log.lutEnabled = true
            try parameters.update(log)
            log.preset = preset
            try parameters.update(log)
            try check(!parameters.values.lutEnabled && parameters.values.lut == identityLUT && parameters.values.lutStrength == 37,
                      "entering an SDR preset must close the LUT and keep the selection and strength")
            try parameters.update(log)
            try check(parameters.values.lutEnabled, "explicit creative LUT activation within SDR must remain available")
        }
        let gate = MonitorWorkGate<Int>()
        let a = MonitorWorkGate<Int>.Identity(epoch: 1, revision: 1, parameters: 1)
        gate.configure(a, active: true)
        let first = gate.offer(1, frameID: 1)!
        for value in 2...100 { try check(gate.offer(value, frameID: UInt64(value)) == nil, "busy gate emitted concurrent work") }
        try check(gate.counters.highWater == 2 && gate.counters.replaced == 98, "gate exceeded busy/latest capacity")
        let latest = gate.finish(first.ticket)!
        try check(latest.payload == 100, "latest replacement lost")
        for next in [MonitorWorkGate<Int>.Identity(epoch: 2, revision: 1, parameters: 1), .init(epoch: 2, revision: 2, parameters: 1), .init(epoch: 2, revision: 2, parameters: 2)] {
            gate.configure(next, active: true)
            try check(!gate.accepts(latest.ticket), "old epoch/revision/parameter completion accepted")
        }
        gate.configure(a, active: false)
        try check(!gate.accepts(first.ticket) && gate.offer(101, frameID: 101) == nil && gate.finish(latest.ticket) == nil, "stop resurrected old work")
        gate.configure(.init(epoch: 3, revision: 3, parameters: 3), active: true)
        let fresh = gate.offer(102, frameID: 102)!
        try check(gate.accepts(fresh.ticket), "new identity cannot resume")
        _ = gate.finish(fresh.ticket)
        for changed in [MonitorWorkGate<Int>.Identity(epoch: 4, revision: 3, parameters: 3), .init(epoch: 3, revision: 4, parameters: 3), .init(epoch: 3, revision: 3, parameters: 4)] {
            gate.configure(fresh.ticket.identity, active: true)
            let work = gate.offer(103, frameID: 103)!
            _ = gate.offer(104, frameID: 104)
            gate.configure(changed, active: true)
            try check(!gate.accepts(work.ticket) && gate.finish(work.ticket) == nil, "each identity dimension must invalidate busy completion and pending")
        }
        gate.configure(a, active: true)
        let beforeResize = gate.offer(105, frameID: 105)!
        gate.configure(a, active: false); gate.configure(a, active: true)
        try check(!gate.accepts(beforeResize.ticket), "same-identity resize/detach invalidation revived in-flight command")
        _ = gate.finish(beforeResize.ticket)
        for redraw in [10.1, 11, 12.5] {
            let valid = MonitorFreshness.completed(received: 10, submitted: redraw, completed: redraw+0.01, now: redraw+0.02)
            try check(valid == (redraw < 11.98), "redrawing same source must not refresh source age")
        }
        try check(!MonitorFreshness.source(received: .nan, now: 1) && !MonitorFreshness.source(received: 2, now: 1), "invalid source clock accepted")
        for edge in [0, 5, 20, 40, 60, 80, 95, 100] {
            let index = edge == 100 ? 6 : [0,5,20,40,60,80,95].firstIndex(of: edge)!
            try check(FalseColorScale.band(Double(edge)/100).hex == FalseColorScale.bands[index].hex, "false color equality boundary")
            if edge > 0 && edge < 100 { try check(FalseColorScale.band(Double(edge)/100-1e-6).hex == FalseColorScale.bands[index-1].hex, "false color lower neighbor") }
        }
        let grid = try MonitorSampleGrid(width: 1920, height: 1080)
        try check(grid.width == 256 && grid.height == 144 && grid.sourcePixel(0, sourceLength: 1920, sampleLength: 256) == 3 && grid.sourcePixel(255, sourceLength: 1920, sampleLength: 256) == 1916, "nearest sample centers")
        try check(MonitorStatistics.bucket(0) == 0 && MonitorStatistics.bucket(1) == 255 && MonitorStatistics.bucket(0.5) == 128, "Y buckets endpoints")
        try check(MonitorStatistics.fresh(received: 10, sampled: 10.1, now: 10.99) && !MonitorStatistics.fresh(received: 10, sampled: 10.99, now: 11), "resampling old source refreshed statistics age")
        var cadence = MonitorStatisticsCadence()
        try check(cadence.admit(frame: 1, received: 10, now: 10) && !cadence.admit(frame: 1, received: 10, now: 10.5) && !cadence.admit(frame: 2, received: 10.1, now: 10.1), "cadence repeated source or exceeded 5Hz")
        try check(cadence.admit(frame: 3, received: 10.21, now: 10.21), "new source not admitted")
        cadence.completed(duration: 0.21, thermalPressure: false); cadence.completed(duration: 0.21, thermalPressure: false)
        try check(cadence.hz == 2 && !cadence.paused, "statistics did not visibly lower 5 to 2Hz")
        cadence.completed(duration: 0.51, thermalPressure: false); cadence.completed(duration: 0.51, thermalPressure: false)
        try check(cadence.paused && !cadence.admit(frame: 4, received: 11, now: 11), "paused statistics admitted work")
        cadence.resume(); try check(cadence.hz == 5 && !cadence.paused, "explicit resume failed")
        for _ in 0..<4 { cadence.completed(duration: 0, thermalPressure: true) }; try check(cadence.paused, "thermal pressure did not bound work")
        print("Monitor tools core checks passed: shared discrete boundaries, sampling centers, buckets, source freshness and 5→2Hz→pause/resume")
        print("Monitor core checks passed: finite atomic parameters/geometry, intact fit layout/anchors, orientation/zoom/pan inverse <=1e-6px, safe hit rejection, restore, busy/latest and stale completion isolation")
    }
}
#endif
