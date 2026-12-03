#if (DEBUG && COLOR_VALIDATION) || COLOR_VALIDATION_CHECKS
import CryptoKit
import Foundation

enum ColorValidationProfile: String, CaseIterable, Codable {
    case sdr
    case nikon

    var preset: MonitorPreset { self == .sdr ? .rec709 : .nLog }
    var title: String { self == .sdr ? "SDR Rec.709" : "Nikon N-Log / BT.2020" }
}

struct ColorValidationReport: Codable {
    enum Status: String, Codable { case pass, warn, fail }

    struct Check: Codable {
        let stage: String
        let name: String
        let status: Status
        let detail: String
        let expected: [Double]?
        let actual: [Double]?
        let tolerance: Double?
        let maxAbsoluteError: Double?

        init(stage: String, name: String, status: Status, detail: String,
             expected: [Double]? = nil, actual: [Double]? = nil, tolerance: Double? = nil) {
            self.stage = stage
            self.name = name
            self.status = status
            self.detail = detail
            self.expected = expected
            self.actual = actual
            self.tolerance = tolerance
            self.maxAbsoluteError = Self.error(expected, actual)
        }

        private static func error(_ expected: [Double]?, _ actual: [Double]?) -> Double? {
            guard let expected, let actual, expected.count == actual.count, !expected.isEmpty,
                  expected.allSatisfy(\.isFinite), actual.allSatisfy(\.isFinite) else { return nil }
            return zip(expected, actual).map { abs($0 - $1) }.max()
        }
    }

    var profile: ColorValidationProfile
    var mode: String
    var input: [String: String]
    var checks: [Check]
    var generatedAt: Date

    init(profile: ColorValidationProfile, mode: String, input: [String: String], checks: [Check]) {
        self.profile = profile
        self.mode = mode
        self.input = input
        self.checks = checks
        generatedAt = Date()
    }

    static func compare(stage: String, name: String, expected: [Double], actual: [Double],
                        tolerance: Double, detail: String = "") -> Check {
        let valid = !expected.isEmpty && expected.count == actual.count && zip(expected, actual).allSatisfy {
            $0.isFinite && $1.isFinite && abs($0 - $1) <= tolerance
        }
        return Check(stage: stage, name: name, status: valid ? .pass : .fail, detail: detail,
                     expected: expected, actual: actual, tolerance: tolerance)
    }

    func export() throws -> [URL] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SeeMoColorValidation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = "\(profile.rawValue)-\(mode)"
        let json = directory.appendingPathComponent(base + ".json")
        let csv = directory.appendingPathComponent(base + ".csv")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            encoder.nonConformingFloatEncodingStrategy = .convertToString(
                positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
            try encoder.encode(self).write(to: json, options: .atomic)
            let prefix = [profile.rawValue, mode, ISO8601DateFormatter().string(from: generatedAt)]
            var rows = ["profile,mode,generated_at,stage,name,status,detail,expected,actual,tolerance,max_absolute_error"]
            rows += input.sorted { $0.key < $1.key }.map { key, value in
                let head = value.trimmingCharacters(in: .whitespacesAndNewlines).first
                let safeValue = head.map { "=+-@".contains($0) } == true ? "'" + value : value
                return (prefix + ["environment", key, "", safeValue, "", "", "", ""]).map(Self.csv).joined(separator: ",")
            }
            rows += checks.map { check in
                let expected = check.expected.map { Self.numbers($0) } ?? ""
                let actual = check.actual.map { Self.numbers($0) } ?? ""
                let tolerance = check.tolerance.map { String($0) } ?? ""
                let error = check.maxAbsoluteError.map { String($0) } ?? ""
                return (prefix + [check.stage, check.name, check.status.rawValue, check.detail, expected, actual, tolerance, error])
                    .map { Self.csv($0) }.joined(separator: ",")
            }
            try (rows.joined(separator: "\n") + "\n").write(to: csv, atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return [json, csv]
    }

    private static func numbers(_ values: [Double]) -> String {
        values.map { String(format: "%.12g", $0) }.joined(separator: " ")
    }

    private static func csv(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

enum ColorValidation {
    static let officialNikonSHA256 = "e898acc5c7d00b145ff64d28ada99fec3aa9c3e321fc9cbfcc1dfdc83de356d5"

    static func yuv(_ codes: [Double], videoRange: Bool, profile: ColorValidationProfile) -> [Double] {
        guard codes.count == 3, codes.allSatisfy(\.isFinite) else {
            return [Double.nan, Double.nan, Double.nan]
        }
        let y = videoRange ? (codes[0] - 16) / 219 : codes[0] / 255
        let cb = (codes[1] - 128) / (videoRange ? 224 : 255)
        let cr = (codes[2] - 128) / (videoRange ? 224 : 255)
        let kr = profile == .sdr ? 0.2126 : 0.2627
        let kb = profile == .sdr ? 0.0722 : 0.0593
        let kg = 1 - kr - kb
        return [
            y + 2 * (1 - kr) * cr,
            y - 2 * kb * (1 - kb) / kg * cb - 2 * kr * (1 - kr) / kg * cr,
            y + 2 * (1 - kb) * cb
        ]
    }

    static func synthesize(profile: ColorValidationProfile) throws -> ColorValidationReport {
        var checks = referenceChecks(profile: profile)
        var input = [
            "profile": profile.title,
            "source": "internal synthetic vectors",
            "range": "explicit test configuration",
            "physicalDisplay": "excluded",
            "operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
            "processorCount": String(ProcessInfo.processInfo.processorCount)
        ]
        let lutURL = profile == .nikon ? try nikonLUTURL() : nil
        if let lutURL {
            let data = try MonitorLUTStore.read(lutURL)
            input["lut"] = lutURL.lastPathComponent
            input["lutSHA256"] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            checks += try nikonChecks(data: data)
        }
        checks += try ColorValidationGPU.syntheticChecks(profile: profile, lutURL: lutURL)
        return ColorValidationReport(profile: profile, mode: "synthetic", input: input, checks: checks)
    }

    static func nikonExpected(_ rgb: [Double]) throws -> [Double] {
        guard rgb.count == 3, rgb.allSatisfy(\.isFinite) else {
            throw MonitorError.invalid("Nikon LUT reference requires three finite RGB values")
        }
        let data = try MonitorLUTStore.read(nikonLUTURL())
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == officialNikonSHA256 else { throw MonitorError.invalid("Nikon technical LUT identity mismatch") }
        return try ReferenceCube(data).sample(rgb)
    }

    private static func referenceChecks(profile: ColorValidationProfile) -> [ColorValidationReport.Check] {
        let black = yuv([16, 128, 128], videoRange: true, profile: profile)
        let white = yuv([235, 128, 128], videoRange: true, profile: profile)
        let fullBlack = yuv([0, 128, 128], videoRange: false, profile: profile)
        let fullWhite = yuv([255, 128, 128], videoRange: false, profile: profile)
        var result = [
            ColorValidationReport.compare(stage: "T0", name: "8-bit limited neutral endpoints",
                expected: [0, 0, 0, 1, 1, 1], actual: black + white, tolerance: 1e-12,
                detail: "Y 16–235, Cb/Cr 16–240, neutral 128"),
            ColorValidationReport.compare(stage: "T0", name: "8-bit full neutral endpoints",
                expected: [0, 0, 0, 1, 1, 1], actual: fullBlack + fullWhite, tolerance: 1e-12,
                detail: "Full-range convention uses 255-span chroma around code 128")
        ]
        let pluge = [12.0, 16, 20].map { yuv([$0, 128, 128], videoRange: true, profile: profile)[0] }
        result.append(.init(stage: "T0", name: "PLUGE and super-level preservation",
            status: pluge[0] < 0 && pluge[1] == 0 && pluge[2] > 0 ? .pass : .fail,
            detail: "Reference conversion preserves footroom before the declared render clamp",
            expected: [-4.0 / 219, 0, 4.0 / 219], actual: pluge, tolerance: 1e-12))
        let ramp = stride(from: 16.0, through: 235, by: 1).map {
            yuv([$0, 128, 128], videoRange: true, profile: profile)[0]
        }
        result.append(.init(stage: "T0", name: "gray ramp monotonicity",
            status: zip(ramp, ramp.dropFirst()).allSatisfy(<) ? .pass : .fail,
            detail: "220 unique ascending luma codes"))
        if profile == .sdr {
            let bars = [[180.0, 128, 128], [145, 147, 44], [51, 109, 212], [28, 212, 120]]
            let expectedBars = [
                0.748858447489, 0.748858447489, 0.748858447489,
                -0.00150890411, 0.748698585794, 0.746435738748,
                0.750367351598, 0.000159861694, 0.002422708741,
                -0.001448336595, 0.001266642243, 0.750644520548
            ]
            result.append(ColorValidationReport.compare(stage: "T0", name: "SMPTE RP 219 75% bar vectors",
                expected: expectedBars, actual: bars.flatMap { yuv($0, videoRange: true, profile: .sdr) },
                tolerance: 1e-9, detail: "white, cyan, red and blue fixed digital anchors; no output clamp"))
            result.append(ColorValidationReport.compare(stage: "T0", name: "8-bit full chromatic vector",
                expected: [1.082351372549, 0.0964829846133, -0.0148658823529],
                actual: yuv([76, 85, 255], videoRange: false, profile: .sdr), tolerance: 1e-10,
                detail: "Fixed full-range Y′CbCr reference preserves super-levels before render clamp"))
            let encoded = bt709OETF(0.18)
            let displayed = pow(0.18, 2.4)
            result.append(ColorValidationReport.compare(stage: "T0", name: "BT.709 OETF and BT.1886 EOTF remain distinct",
                expected: [0.409007728864, 0.0163175146863], actual: [encoded, displayed], tolerance: 1e-10))
        } else {
            let neutral = yuv([128, 128, 128], videoRange: false, profile: .nikon)
            let expected = [Double](repeating: 128.0 / 255, count: 3)
            result.append(ColorValidationReport.compare(stage: "T0", name: "BT.2020 neutral matrix",
                expected: expected, actual: neutral, tolerance: 1e-12))
        }
        return result
    }

    private static func bt709OETF(_ linear: Double) -> Double {
        linear < 0.018 ? 4.5 * linear : 1.099 * pow(linear, 0.45) - 0.099
    }

    private static func nikonLUTURL() throws -> URL {
        #if COLOR_VALIDATION_CHECKS
        if let explicit = ProcessInfo.processInfo.environment["COLOR_VALIDATION_LUT"] {
            return URL(fileURLWithPath: explicit)
        }
        if let argument = CommandLine.arguments.dropFirst().first(where: { $0.hasSuffix(".cube") }) {
            return URL(fileURLWithPath: argument)
        }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("resources/3DLUT/N-Log_BT2020_to_REC709_BT1886_size_33.cube")
        if FileManager.default.fileExists(atPath: local.path) { return local }
        #endif
        let entry = MonitorLUTStore.nikonEntries[0]
        let filename = (entry.name as NSString).deletingPathExtension
        if let bundled = Bundle.main.url(forResource: filename,
                                         withExtension: "cube", subdirectory: "3DLUT") { return bundled }
        throw MonitorError.invalid("Nikon official technical LUT is unavailable")
    }

    private static func nikonChecks(data: Data) throws -> [ColorValidationReport.Check] {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == officialNikonSHA256 else {
            return [.init(stage: "T0", name: "Nikon technical LUT identity", status: .fail,
                          detail: "SHA-256 does not match Nikon Technical LUT 2.00; numeric comparisons omitted")]
        }
        let table = try ReferenceCube(data)
        let grid = table.sample([7.0 / 32, 13.0 / 32, 24.0 / 32])
        let offGrid = table.sample([0.23, 0.42, 0.67])
        let clamped = table.sample([-0.1, 0.4, 1.01])
        return [
            .init(stage: "T0", name: "Nikon technical LUT identity",
                  status: table.dimension == 33 ? .pass : .fail,
                  detail: "SHA-256 pinned to Nikon Technical LUT 2.00; absent DOMAIN defaults to 0…1"),
            ColorValidationReport.compare(stage: "T0", name: "independent LUT grid/axis oracle",
                     expected: [0.0971237, 0.658763, 0.920058], actual: grid, tolerance: 1e-7),
            ColorValidationReport.compare(stage: "T0", name: "independent trilinear oracle",
                     expected: [0.06159897648, 0.623131925888, 0.871169734656], actual: offGrid, tolerance: 1e-10),
            ColorValidationReport.compare(stage: "T0", name: "independent domain clamp oracle",
                     expected: [0.4748944, 0.8632210, 0.9842712], actual: clamped, tolerance: 1e-7)
        ]
    }

    private struct ReferenceCube {
        let dimension: Int
        let values: [[Double]]

        init(_ data: Data) throws {
            guard let text = String(data: data, encoding: .utf8) else { throw MonitorError.invalid("LUT is not UTF-8") }
            var dimension = 0
            var values = [[Double]]()
            for raw in text.components(separatedBy: .newlines) {
                let line = (raw.split(separator: "#", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.first == "LUT_3D_SIZE", fields.count == 2 { dimension = Int(fields[1]) ?? 0; continue }
                if fields.first == "DOMAIN_MIN" || fields.first == "DOMAIN_MAX" || fields.first == "TITLE" { continue }
                if fields.count == 3, let r = Double(fields[0]), let g = Double(fields[1]), let b = Double(fields[2]) {
                    values.append([r, g, b])
                }
            }
            guard dimension == 33, values.count == dimension * dimension * dimension else {
                throw MonitorError.invalid("Nikon reference LUT grid is invalid")
            }
            self.dimension = dimension
            self.values = values
        }

        func sample(_ rgb: [Double]) -> [Double] {
            let p = rgb.map { min(1, max(0, $0)) * Double(dimension - 1) }
            let low = p.map { Int(floor($0)) }
            let high = low.map { min(dimension - 1, $0 + 1) }
            let fraction = zip(p, low).map { $0 - Double($1) }
            var output = [Double](repeating: 0, count: 3)
            for bz in 0...1 { for gy in 0...1 { for rx in 0...1 {
                let r = rx == 0 ? low[0] : high[0], g = gy == 0 ? low[1] : high[1], b = bz == 0 ? low[2] : high[2]
                let weight = (rx == 0 ? 1 - fraction[0] : fraction[0])
                    * (gy == 0 ? 1 - fraction[1] : fraction[1])
                    * (bz == 0 ? 1 - fraction[2] : fraction[2])
                let value = values[b * dimension * dimension + g * dimension + r]
                for channel in 0..<3 { output[channel] += value[channel] * weight }
            } } }
            return output
        }
    }
}

#if COLOR_VALIDATION_CHECKS
@main enum ColorValidationChecks {
    static func main() throws {
        try ColorValidationCapture.check()
        var failed = false
        for profile in ColorValidationProfile.allCases {
            let report = try ColorValidation.synthesize(profile: profile)
            let files = try report.export()
            failed = failed || report.checks.contains { $0.status != .pass }
            print("\(profile.title): \(report.checks.filter { $0.status == .pass }.count) PASS, \(report.checks.filter { $0.status == .warn }.count) WARN, \(report.checks.filter { $0.status == .fail }.count) FAIL")
            print(files.map(\.path).joined(separator: "\n"))
        }
        if failed { exit(EXIT_FAILURE) }
    }
}
#endif
#endif
