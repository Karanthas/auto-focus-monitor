import SwiftUI
import UIKit
import AVFoundation
import VideoToolbox
import ExternalAccessory
import os
import UniformTypeIdentifiers

@main struct SeeMoMonitorApp: App {
    @StateObject private var session = MonitorSession()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            MonitorScreen(session: session)
                .task { session.activateMonitoring() }
                .onChange(of: phase) { session.sceneChanged($0) }
        }
    }
}

private enum MonitorTool: String, CaseIterable, Identifiable {
    case peaking = "PEAKING", zebra = "ZEBRA", falseColor = "FALSE COLOR", lut = "LUT"
    case guides = "GUIDES", zoom = "ZOOM", scopes = "SCOPES", more = "MORE"

    var id: Self { self }
    var title: String {
        switch self {
        case .peaking: return "峰值"
        case .zebra: return "斑马纹"
        case .falseColor: return "伪色"
        case .lut: return "LUT"
        case .guides: return "构图"
        case .zoom: return "缩放"
        case .scopes: return "示波器"
        case .more: return "更多设置"
        }
    }
    var icon: String {
        switch self {
        case .peaking: return "mountain.2"
        case .zebra: return "line.diagonal"
        case .falseColor: return "square.on.square"
        case .lut: return "cube"
        case .guides: return "viewfinder"
        case .zoom: return "plus.magnifyingglass"
        case .scopes: return "waveform.path"
        case .more: return "ellipsis"
        }
    }
    var settingsDetail: String {
        switch self {
        case .peaking: return "边缘颜色与强度"
        case .zebra: return "亮度阈值与纹理"
        case .falseColor: return "信号码值与色阶图例"
        case .lut: return "显示转换、导入与强度"
        case .guides: return "安全框、中心标记与遮罩"
        case .zoom: return "局部倍率、方向与镜像"
        case .scopes: return "直方图、波形与矢量示波器"
        case .more: return "布局、输入与连接"
        }
    }
}

private enum MonitorDensity: String, CaseIterable {
    case picturePriority, balanced, dataPriority

    var title: String {
        switch self {
        case .picturePriority: return "画面优先"
        case .balanced: return "平衡"
        case .dataPriority: return "数据优先"
        }
    }

    var detail: String {
        switch self {
        case .picturePriority: return "收紧工具栏，优先显示所选示波器。"
        case .balanced: return "同栏显示音频和所选图表，波形与直方图可切换。"
        case .dataPriority: return "给示波器更多绘图空间，信息栏可滚动。"
        }
    }
}

private struct MonitorScreen: View {
    @ObservedObject var session: MonitorSession
    @State private var connection = false
    @State private var panel: MonitorTool?
    @State private var colorSettings = false
    @State private var layoutSettings = false
    @State private var importingLUT = false
    @State private var lutErrorExpanded = false
    @State private var lutNameExpanded = false
    @State private var pinchStart: Double?
    @State private var panStart: (point: MonitorPoint, dx: Double, dy: Double)?
    @State private var chromeVisible = true
    @State private var lastInteraction = ProcessInfo.processInfo.systemUptime
    @State private var batteryLevel: Float = -1
    @State private var restoredTools = false
    @AppStorage("cine.autoHideHUD") private var autoHide = true
    @AppStorage("cine.displayDensity") private var density: MonitorDensity = .balanced
    @AppStorage("cine.videoAnchor") private var videoAnchor: MonitorAnchor = .automatic
    @AppStorage("cine.overlayScopes") private var overlayScopes = false
    @AppStorage("cine.inputPreset") private var savedPreset = MonitorPreset.unknown.rawValue
    @AppStorage("cine.nLogViewAssist") private var savedViewAssist = true
    @AppStorage("cine.nLogCodeRange") private var savedLogRange = "decoded"
    @AppStorage("cine.toolSwitches") private var toolSwitches = 64 | 128
    @AppStorage("cine.lastScopes") private var lastScopes = 3
    @AppStorage("cine.lastGuides") private var lastGuides = 1
    @AppStorage("cine.lastZoom") private var lastZoom = 2.0
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sizeCategory) private var sizeCategory
    private let clock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    private let hudHeight: CGFloat = 50
    private var dockHeight: CGFloat { density == .picturePriority ? 48 : 60 }
    private let accent = MonitorUI.accent
    private let warning = MonitorUI.warning
    private let errorColor = MonitorUI.error
    private let secondary = MonitorUI.secondary
    private var hudColor: Color { MonitorUI.background.opacity(contrast == .increased ? 1 : 0.95) }
    private var p: MonitorParameters.Values { session.monitorParameters.values }
    private var scopeBits: Int { (p.histogramEnabled ? 1 : 0) | (p.waveformEnabled ? 2 : 0) | (p.vectorscopeEnabled ? 4 : 0) }
    private var guideBits: Int { (p.safe90 ? 1 : 0) | (p.safe80 ? 2 : 0) | (p.centerGuide ? 4 : 0) }
    private var switches: Int {
        (p.peakEnabled ? 1 : 0) | (p.zebraEnabled ? 2 : 0) | (p.falseColorEnabled ? 4 : 0)
        | (guideBits << 3) | ((scopeBits & 3) << 6) | (p.vectorscopeEnabled ? 512 : 0)
    }

    var body: some View {
        GeometryReader { window in
            let margin: CGFloat = window.safeAreaInsets.leading > 0 || window.safeAreaInsets.trailing > 0 ? 12 : 16
            ZStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: hudHeight)
                    GeometryReader { workspace in monitorWorkspace(size: workspace.size) }
                    Color.clear.frame(height: dockHeight)
                }
                VStack(spacing: 8) {
                    statusHUD
                    notices
                    Spacer(minLength: 0)
                    if chromeVisible || !session.monitorVisible { dock.padding(.horizontal, margin) }
                }
                if let panel {
                    settings(panel)
                        .frame(width: min(328, max(0, window.size.width - margin*2)))
                        .frame(maxHeight: max(0, window.size.height - hudHeight - dockHeight - 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(.trailing, margin)
                        .padding(.bottom, dockHeight + 8)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
            }
            .background(MonitorUI.background.ignoresSafeArea())
        }
        .font(.callout)
        .foregroundColor(MonitorUI.foreground)
        .tint(accent)
        .preferredColorScheme(.dark)
        .onReceive(clock) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            if autoHide, chromeVisible, panel == nil, session.monitorVisible, pinchStart == nil, panStart == nil, now-lastInteraction >= 3 {
                setChrome(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
            batteryLevel = UIDevice.current.batteryLevel
        }
        .onChange(of: session.running) { _ in touchChrome() }
        .onChange(of: p.preset) { preset in
            savedPreset = preset.rawValue
        }
        .onChange(of: p.nLogViewAssist) { savedViewAssist = $0 }
        .onChange(of: p.nLogCodeRange) { savedLogRange = $0.rawValue }
        .onChange(of: switches) { value in if restoredTools { toolSwitches = value } }
        .onChange(of: scopeBits) { value in if value != 0 { lastScopes = value } }
        .onChange(of: guideBits) { value in if value != 0 { lastGuides = value } }
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            batteryLevel = UIDevice.current.batteryLevel
            session.loadLUTLibrary()
            if !restoredTools {
                let saved = toolSwitches
                session.changeMonitor {
                    $0.preset = MonitorPreset(rawValue: savedPreset) ?? .unknown
                    $0.nLogViewAssist = savedViewAssist
                    $0.nLogCodeRange = MonitorLogCodeRange(rawValue: savedLogRange) ?? .decoded
                    $0.peakEnabled = saved & 1 != 0
                    $0.zebraEnabled = saved & 2 != 0
                    $0.falseColorEnabled = saved & 4 != 0
                    $0.safe90 = saved & 8 != 0
                    $0.safe80 = saved & 16 != 0
                    $0.centerGuide = saved & 32 != 0
                    $0.histogramEnabled = saved & 64 != 0
                    $0.waveformEnabled = saved & 128 != 0
                    $0.vectorscopeEnabled = saved & 512 != 0
                }
                restoredTools = true
            }
        }
        .fileImporter(isPresented: $importingLUT, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let url = urls.first { session.importLUT(url) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { session.lutFailure = "无法选择 LUT：\(error.localizedDescription)；保留当前选择。" }
            }
        }
        .sheet(isPresented: $connection) { connectionDetails }
    }

    private func monitorWorkspace(size: CGSize) -> some View {
        let sourceAspect = session.sourceAspect ?? 16.0 / 9
        let aspect = p.quarterTurns.isMultiple(of: 2) ? sourceAspect : 1 / sourceAspect
        let picturePriority = density == .picturePriority
        let dataPriority = density == .dataPriority
        let layout = try? MonitorDisplayLayout(width: size.width, height: size.height, aspect: aspect, anchor: videoAnchor)
        let video = layout?.video ?? MonitorRect(x: 0, y: 0, width: size.width, height: size.height)
        let information = layout?.information
        let verticalRail = information?.y == 0 || (information?.height ?? 0) >= 174
        let padding: CGFloat = 7
        let spacing: CGFloat = 8
        let horizontalAudioWidth: CGFloat = 174
        let compactAudio = dataPriority && verticalRail && (information?.width ?? 0) >= 232
        // Both layouts consume the spare space from Aspect Fit.
        let audioAllowance: CGFloat = compactAudio ? 43 : 58
        let scopeHeight = max(0, (information?.height ?? 0) - padding * 2 - (verticalRail ? audioAllowance + spacing : 0))
        let scopeWidth = max(0, (information?.width ?? 0) - padding * 2 - (verticalRail ? 0 : horizontalAudioWidth + spacing))
        let useDockedScopes = !overlayScopes && scopeBits != 0 && scopeHeight >= 104 && scopeWidth >= 132

        return ZStack(alignment: .topLeading) {
            videoCanvas
                .frame(width: video.width, height: video.height)
                .position(x: video.x + video.width/2, y: video.y + video.height/2)
            if let information {
                let scopeSize = CGSize(width: scopeWidth, height: scopeHeight)
                let audio = MonitorAudioCard(audio: session.audio, videoAvailable: session.monitorVisible, compact: compactAudio)
                Group {
                    if verticalRail {
                        ScrollView(showsIndicators: dataPriority) {
                            VStack(spacing: spacing) {
                                if useDockedScopes { dockedScopes(size: scopeSize) }
                                audio
                                if dataPriority { monitorAssists }
                            }.padding(padding)
                        }
                        .id(density)
                    } else {
                        HStack(spacing: spacing) {
                            if useDockedScopes { dockedScopes(size: scopeSize) }
                            audio.frame(maxWidth: useDockedScopes ? horizontalAudioWidth : 270)
                        }.padding(.horizontal, padding)
                    }
                }
                .frame(width: information.width, height: information.height)
                .clipped()
                .position(x: information.x + information.width/2, y: information.y + information.height/2)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: density)
            }
            if scopeBits != 0 && !useDockedScopes {
                MonitorScopeOverlay(session: session, size: CGSize(width: video.width, height: video.height),
                                    topInset: 0, bottomInset: 0, singlePanel: picturePriority)
                    .position(x: video.x + video.width/2, y: video.y + video.height/2)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func dockedScopes(size: CGSize) -> some View {
        MonitorDockedScopes(session: session, size: size, singlePanel: density == .picturePriority)
    }

    private var monitorAssists: some View {
        let renderingAvailable = session.monitorVisible && p.preset != .unknown
        return MonitorCard(title: "MONITOR ASSISTS", compact: true) {
            if p.peakEnabled { monitorAssistRow("峰值 \(Int(p.peakStrength))%", available: renderingAvailable) }
            if p.zebraEnabled { monitorAssistRow("斑马 ≥\(Int(p.zebraThreshold))%", available: renderingAvailable) }
            if p.falseColorEnabled { monitorAssistRow("伪色", available: renderingAvailable) }
            if guideBits != 0 { monitorAssistRow("构图 · \(p.guideAspect.rawValue)", available: session.monitorVisible) }
            if p.maskEnabled { monitorAssistRow("遮罩 · \(p.mask.rawValue)", available: session.monitorVisible) }
            if activeAssistCount == 0 {
                Text("未开启分析或构图辅助").font(.caption).foregroundColor(secondary)
            }
        }
    }

    private var activeAssistCount: Int {
        [p.peakEnabled, p.zebraEnabled, p.falseColorEnabled, guideBits != 0, p.maskEnabled].filter { $0 }.count
    }

    private func monitorAssistRow(_ label: String, available: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(available ? MonitorUI.normal : warning).frame(width: 5, height: 5).accessibilityHidden(true)
            Text(available ? label : "\(label) · \(session.monitorVisible ? "待设色彩" : "等待画面")")
        }.font(.caption).monospacedDigit()
    }

    private var liveSpec: String {
        session.monitorVisible && !session.actualSpec.isEmpty ? session.actualSpec : "等待视频"
    }

    private var liveCodec: String {
        session.monitorVisible && !session.actualCodec.isEmpty ? session.actualCodec : "编码未知"
    }

    private var lutSummary: String {
        guard p.lutEnabled else { return "LUT 关闭" }
        guard p.canApplyLUT else { return "LUT 待 N-Log 输入" }
        return p.lut.map { "LUT \($0.title ?? session.selectedLUTEntry?.name ?? "应用中")" } ?? "LUT 应用中"
    }

    private var inputInterpretation: String {
        switch p.preset {
        case .unknown: return "色彩未知"
        case .rec709: return "Rec.709（预设）"
        case .rec601: return "601 矩阵（预设）"
        case .nLog: return "N-Log（预设）"
        case .nRawSDR: return "N-RAW · SDR HDMI"
        case .nRawNLog: return "N-RAW · N-Log HDMI"
        }
    }

    private var videoCanvas: some View {
        ZStack {
            MonitorView(session: session)
            if !session.monitorVisible { Color.black.allowsHitTesting(false) }
            framingOverlay.allowsHitTesting(false)
            Rectangle().fill(.clear).contentShape(Rectangle())
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { tap in
                    if panel != nil { showPanel(nil); return }
                    switch tap {
                    case .first(_): session.restorePicture(); touchChrome()
                    case .second(_): lastInteraction = ProcessInfo.processInfo.systemUptime; setChrome(!chromeVisible)
                    }
                })
                .simultaneousGesture(MagnificationGesture().onChanged { value in
                    guard panel == nil else { return }
                    if pinchStart == nil { pinchStart = p.zoom }
                    setZoom((pinchStart ?? 1)*value)
                }.onEnded { _ in
                    pinchStart = nil
                    if p.zoom > 1 { lastZoom = p.zoom }
                    touchChrome()
                })
                .simultaneousGesture(DragGesture().onChanged { value in
                    guard panel == nil, p.zoom > 1 else { return }
                    if panStart == nil, let geometry = session.monitorGeometry {
                        panStart = (p.pan, max(1, geometry.screen.width*(p.zoom-1)/2), max(1, geometry.screen.height*(p.zoom-1)/2))
                    }
                    guard let start = panStart else { return }
                    session.changeMonitor {
                        $0.pan = MonitorPoint(x: min(1, max(-1, start.point.x-value.translation.width/start.dx)),
                                              y: min(1, max(-1, start.point.y-value.translation.height/start.dy)))
                    }
                }.onEnded { _ in if panStart != nil { panStart = nil; touchChrome() } })
                .accessibilityLabel("监看画面")
                .accessibilityHint("轻触切换工具栏，双指缩放，双击还原")
                .accessibilityAction { touchChrome() }
            if !session.monitorVisible {
                emptyVideo
            }
        }
        .clipped()
    }

    private var emptyVideo: some View {
        let message = session.busy ? "正在连接 SeeMo" : session.accessoryConnected ? "等待相机 HDMI"
            : session.running ? "等待 SeeMo 接入" : "连接 SeeMo"
        return MonitorCard {
            Label(message, systemImage: "video.slash")
                .font(.system(size: 16, weight: .semibold)).foregroundColor(statusColor)
            Text(session.accessoryConnected ? "打开相机并保持视频取景" : "Nikon → HDMI → SeeMo → iPhone")
                .font(.caption).foregroundColor(secondary)
            Button(session.running ? "重试连接" : "连接监看") { retry() }
                .buttonStyle(MonitorActionStyle(.primary)).disabled(session.busy)
        }.frame(maxWidth: 276).padding(.horizontal, 14)
    }

    private var statusHUD: some View {
        Button { connection = true; touchChrome() } label: {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Label {
                        Text(hudStatus).fontWeight(.semibold)
                    } icon: {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                    }
                    Rectangle().fill(MonitorUI.border).frame(width: 1, height: 12)
                        .accessibilityHidden(true)
                    Text(liveSpec).fontWeight(.semibold).layoutPriority(1)
                    Text(liveCodec).foregroundColor(secondary)
                    Spacer(minLength: 0)
                    if batteryLevel >= 0 {
                        let percent = Int((batteryLevel * 100).rounded())
                        Label("\(percent)%", systemImage: batteryIcon)
                            .foregroundColor(secondary)
                            .accessibilityLabel("iPhone 电量 \(percent)%")
                    }
                }
                .font(.system(size: 12))
                .frame(height: 28)

                Rectangle().fill(MonitorUI.border).frame(height: 1).accessibilityHidden(true)

                HStack(spacing: 12) {
                    Label(inputInterpretation, systemImage: "circle.lefthalf.filled")
                        .accessibilityLabel("输入色彩 \(inputInterpretation)")
                        .layoutPriority(1)
                    Label(lutSummary, systemImage: "cube")
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(density.title).fontWeight(.semibold)
                        .foregroundColor(density == .balanced ? secondary : accent)
                        .accessibilityLabel("显示布局 \(density.title)")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.system(size: 11))
                .foregroundColor(secondary)
                .frame(maxHeight: .infinity)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .monospacedDigit()
            .padding(.horizontal, 14)
            .frame(height: hudHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开视频和连接详情")
        .background(hudColor.ignoresSafeArea(edges: [.top, .horizontal]))
    }

    private var hudStatus: String {
        if sdkInputLost { return "SEEMO · HDMI 无信号" }
        if !session.monitorFailure.isEmpty { return "SEEMO · 异常" }
        if session.live { return "SEEMO" }
        if session.monitorVisible { return "SEEMO · 画面已接入" }
        if session.busy { return "SEEMO · 连接中" }
        if session.accessoryConnected { return "SEEMO · 无视频" }
        return session.running ? "SEEMO · 连接中" : "SEEMO · 未连接"
    }

    private var sdkInputLost: Bool {
        session.accessoryConnected && session.connectionReadout.signalValid == false && session.connectionReadout.signalSource == "SDK-input-lost"
    }

    private var batteryIcon: String {
        switch batteryLevel {
        case 0.875...: return "battery.100percent"
        case 0.625...: return "battery.75percent"
        case 0.375...: return "battery.50percent"
        case 0.125...: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    private var statusColor: Color {
        if sdkInputLost { return warning }
        if !session.monitorFailure.isEmpty { return errorColor }
        if session.live { return MonitorUI.normal }
        if session.monitorVisible || session.accessoryConnected { return warning }
        return session.running || session.busy ? accent : secondary
    }

    private var notices: some View {
        VStack(spacing: 4) {
            if !session.monitorFailure.isEmpty {
                monitorNotice(session.monitorFailure, color: statusColor) {
                    Button("详情") { connection = true }.buttonStyle(MonitorActionStyle(.secondary, fillsWidth: false))
                }
            } else if !session.toolFailure.isEmpty {
                monitorNotice(session.toolFailure, color: warning) { EmptyView() }
            } else if session.monitorVisible, p.preset == .unknown, p.peakEnabled || p.zebraEnabled || p.falseColorEnabled || scopeBits != 0 {
                Button { showPanel(.more, color: true) } label: {
                    monitorNotice("设置输入色彩", color: warning) { EmptyView() }.frame(minHeight: 44)
                }.buttonStyle(.plain)
            }
            if p.zoom > 1 {
                Text(String(format: "局部放大 %.1f× · 拖动平移", p.zoom)).monospacedDigit().padding(8).monitorCardSurface()
            }
            if p.falseColorEnabled, p.preset != .unknown, chromeVisible, panel == nil {
                compactLegend
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func monitorNotice<Action: View>(_ text: String, color: Color, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 9) {
            Label(text, systemImage: "exclamationmark.triangle").font(.caption.weight(.medium))
                .foregroundColor(color).lineLimit(2)
            action()
        }.padding(.horizontal, 10).padding(.vertical, 6).monitorCardSurface()
    }

    private var dock: some View {
        HStack(spacing: 0) {
            ForEach(MonitorTool.allCases) { tool in
                let active = toolIsActive(tool)
                VStack(spacing: 4) {
                    Image(systemName: tool.icon).font(.system(size: 21, weight: .medium)).frame(height: 23)
                    Text(tool.rawValue).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.72)
                }
                .frame(maxWidth: .infinity)
                .frame(height: dockHeight)
                .foregroundColor(active ? accent : MonitorUI.foreground)
                .overlay(alignment: .bottom) {
                    if active { Capsule().fill(accent).frame(width: 28, height: 2).padding(.bottom, 3).allowsHitTesting(false) }
                }
                .contentShape(Rectangle())
                .gesture(LongPressGesture(minimumDuration: 0.45).exclusively(before: TapGesture()).onEnded { gesture in
                    switch gesture {
                    case .first(_): showPanel(tool)
                    case .second(_): toggle(tool)
                    }
                })
                .accessibilityLabel(tool.title)
                .accessibilityValue(tool == .more ? "" : active ? "开启" : "关闭")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { toggle(tool) }
                .accessibilityAction(named: Text("设置")) { showPanel(tool) }
            }
        }
        .monitorCardSurface()
        .transition(.opacity)
    }

    private func toolIsActive(_ tool: MonitorTool) -> Bool {
        switch tool {
        case .peaking: return p.peakEnabled
        case .zebra: return p.zebraEnabled
        case .falseColor: return p.falseColorEnabled
        case .lut: return p.lutEnabled && p.canApplyLUT
        case .guides: return guideBits != 0
        case .zoom: return p.zoom > 1
        case .scopes: return scopeBits != 0
        case .more: return panel != nil
        }
    }
    private func toggle(_ tool: MonitorTool) {
        touchChrome()
        if tool == .more { showPanel(panel == .more && !colorSettings && !layoutSettings ? nil : .more); return }
        if tool == .lut && !p.canApplyLUT { showPanel(.lut); return }
        session.changeMonitor {
            switch tool {
            case .peaking: $0.peakEnabled.toggle()
            case .zebra: $0.zebraEnabled.toggle()
            case .falseColor: $0.falseColorEnabled.toggle()
            case .lut: $0.lutEnabled.toggle()
            case .guides:
                let bits = guideBits != 0 ? 0 : max(1, lastGuides & 7)
                $0.safe90 = bits & 1 != 0; $0.safe80 = bits & 2 != 0; $0.centerGuide = bits & 4 != 0
            case .zoom:
                if $0.zoom > 1 { lastZoom = $0.zoom; $0.zoom = 1; $0.pan = .zero }
                else { $0.zoom = lastZoom.isFinite ? min(4, max(1.1, lastZoom)) : 2 }
            case .scopes:
                let bits = scopeBits == 0 ? max(1, lastScopes & 7) : 0
                $0.histogramEnabled = bits & 1 != 0; $0.waveformEnabled = bits & 2 != 0; $0.vectorscopeEnabled = bits & 4 != 0
            case .more: break
            }
        }
    }
    private func setZoom(_ zoom: Double) {
        session.changeMonitor { $0.zoom = min(4, max(1, zoom)); if $0.zoom == 1 { $0.pan = .zero } }
    }
    private func touchChrome() {
        lastInteraction = ProcessInfo.processInfo.systemUptime
        setChrome(true)
    }
    private func setChrome(_ visible: Bool) {
        guard visible != chromeVisible else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { chromeVisible = visible }
    }
    private func showPanel(_ tool: MonitorTool?, color: Bool = false, layout: Bool = false) {
        touchChrome()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            colorSettings = color
            layoutSettings = layout
            panel = tool
        }
    }
    private func retry() {
        touchChrome()
        session.retryConnection()
    }
    private func binding<T>(_ key: WritableKeyPath<MonitorParameters.Values, T>) -> Binding<T> {
        Binding(get: { p[keyPath: key] }, set: { new in session.changeMonitor { $0[keyPath: key] = new } })
    }
    private func settings(_ tool: MonitorTool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if tool != .more || colorSettings || layoutSettings {
                    Button { showPanel(.more) } label: {
                        Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("返回更多设置")
                }
                Text(layoutSettings ? "显示布局" : colorSettings ? "输入色彩" : tool.title)
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { showPanel(nil) } label: {
                    Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("关闭工具设置")
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 52)
            Rectangle().fill(MonitorUI.border).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                    toolSettings(tool)
                    if !session.parameterFailure.isEmpty {
                        MonitorCard(compact: true) {
                            Label(session.parameterFailure, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundColor(MonitorUI.warning)
                        }
                    }
                }.padding(MonitorUI.inset).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(MonitorUI.background)
        .clipShape(RoundedRectangle(cornerRadius: MonitorUI.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: MonitorUI.radius, style: .continuous).stroke(MonitorUI.border).allowsHitTesting(false))
    }

    @ViewBuilder private func toolSettings(_ tool: MonitorTool) -> some View {
        switch tool {
        case .peaking:
            MonitorCard {
                settingToggle("峰值辅助", detail: "边缘辅助，不代表已合焦。", isOn: binding(\.peakEnabled))
            }
            MonitorCard(title: "颜色") {
                MonitorSegments(selection: binding(\.peakColor), options: MonitorPeakColor.allCases) { $0.rawValue }
            }
            MonitorCard(title: "强度", status: "\(Int(p.peakStrength))%") {
                Slider(value: binding(\.peakStrength), in: 0...100, step: 1)
                    .tint(MonitorUI.accent).frame(minHeight: 44).accessibilityLabel("峰值强度")
            }
            MonitorCard(compact: true) {
                availability
                Button("恢复默认值") { session.changeMonitor { $0.peakEnabled = false; $0.peakStrength = 50; $0.peakColor = .cyan } }
                    .buttonStyle(MonitorActionStyle(.secondary))
            }
        case .zebra:
            MonitorCard {
                settingToggle("斑马纹", detail: "高亮区域以纹理标记。", isOn: binding(\.zebraEnabled))
            }
            MonitorCard(title: "亮度阈值", status: "≥\(Int(p.zebraThreshold))%") {
                Slider(value: binding(\.zebraThreshold), in: 0...100, step: 1)
                    .tint(MonitorUI.accent).frame(minHeight: 44).accessibilityLabel("斑马亮度阈值")
            }
            MonitorCard(title: "纹理样式") {
                MonitorSegments(selection: binding(\.zebraStyle), options: MonitorZebraStyle.allCases) { $0.rawValue }
            }
            MonitorCard(compact: true) {
                availability
                Button("恢复默认值") { session.changeMonitor { $0.zebraEnabled = false; $0.zebraThreshold = 95; $0.zebraStyle = .fine } }
                    .buttonStyle(MonitorActionStyle(.secondary))
            }
        case .falseColor:
            MonitorCard {
                settingToggle("伪色", detail: p.preset.isNLog ? "N-Log Y′ · 归一化信号" : "SDR Y′ · 归一化信号", isOn: binding(\.falseColorEnabled))
            }
            MonitorCard(title: "信号区间") { falseColorLegend }
            MonitorCard(compact: true) {
                availability
                Button("正常画面") { session.changeMonitor { $0.falseColorEnabled = false } }
                    .buttonStyle(MonitorActionStyle(.secondary))
            }
        case .lut:
            lutControls
        case .guides:
            MonitorCard(title: "安全框与标记") {
                settingToggle("90% 安全框", isOn: binding(\.safe90))
                settingToggle("80% 安全框", isOn: binding(\.safe80))
                settingToggle("中心标记", isOn: binding(\.centerGuide))
                aspectPicker("安全框比例", selection: binding(\.guideAspect))
            }
            MonitorCard(title: "遮罩") {
                settingToggle("启用遮罩", isOn: binding(\.maskEnabled))
                aspectPicker("遮罩比例", selection: binding(\.mask))
            }
            Button("恢复默认值") {
                session.changeMonitor {
                    $0.safe90 = false; $0.safe80 = false; $0.centerGuide = false; $0.guideAspect = .original
                    $0.maskEnabled = false; $0.mask = .scope
                }
            }.buttonStyle(MonitorActionStyle(.secondary))
        case .zoom:
            MonitorCard(title: "倍率") {
                MonitorSegments(selection: Binding(get: { p.zoom }, set: {
                    setZoom($0)
                    if $0 > 1 { lastZoom = $0 }
                }), options: [1.0, 1.5, 2.0, 3.0, 4.0]) { String(format: "%g×", $0) }
                Text("1× 显示完整画面，较高倍率用于局部检查。")
                    .font(.caption).foregroundColor(MonitorUI.secondary)
            }
            MonitorCard(title: "显示变换") {
                settingToggle("水平镜像", isOn: binding(\.mirrored))
                MonitorSectionHeader(title: "显示方向", compact: true)
                MonitorSegments(selection: binding(\.quarterTurns), options: [0, 1, 2, 3]) { "\($0 * 90)°" }
            }
            Button("还原画面") { session.restorePicture() }
                .buttonStyle(MonitorActionStyle(.secondary))
        case .scopes:
            MonitorScopeSettings(session: session)
            MonitorCard(title: "统计", compact: true) {
                availability
                if session.statisticsState.contains("降频") || session.statisticsState.contains("暂停") {
                    Button("恢复统计") { session.resumeStatistics?() }
                        .buttonStyle(MonitorActionStyle(.secondary))
                }
                if !session.statisticsMetrics.isEmpty { Text(session.statisticsMetrics).font(.caption).foregroundColor(MonitorUI.secondary) }
                if !session.rendererMetrics.isEmpty { Text(session.rendererMetrics).font(.caption).foregroundColor(MonitorUI.secondary) }
            }
        case .more:
            if layoutSettings {
                layoutControls
            } else if colorSettings {
                colorControls
            } else {
                MonitorCard(title: "监看设置", compact: true) {
                    settingsRow("显示布局", icon: "rectangle.split.2x1", detail: "界面密度、画面位置与示波器叠加") { showPanel(.more, layout: true) }
                    ForEach(MonitorTool.allCases.filter { $0 != .more }) { item in
                        settingsRow(item.title, icon: item.icon, detail: item.settingsDetail) { showPanel(item) }
                    }
                }
                MonitorCard(title: "系统与行为", compact: true) {
                    settingsRow("输入色彩", icon: "circle.lefthalf.filled", detail: "SDR、N-Log 与 N-RAW HDMI") { showPanel(.more, color: true) }
                    settingsRow("连接详情", icon: "cable.connector", detail: "连接状态与诊断") { showPanel(nil); connection = true }
                    settingToggle("3 秒后隐藏工具栏", detail: "监看时收起工具栏，连接状态保持可见。", isOn: $autoHide)
                    Button("关闭全部辅助") { session.disableAssists() }
                        .buttonStyle(MonitorActionStyle(.secondary))
                }
            }
        }
    }

    private var layoutControls: some View {
        Group {
            MonitorCard(title: "界面密度") {
                MonitorSegments(selection: Binding(get: { density }, set: selectDensity), options: MonitorDensity.allCases) { $0.title }
                Text(density.detail)
                    .font(.caption).foregroundColor(MonitorUI.secondary)
            }
            MonitorCard(title: "画面位置") {
                MonitorSegments(selection: $videoAnchor, options: MonitorAnchor.allCases) {
                    switch $0 { case .automatic: return "自动"; case .left: return "固定左侧"; case .right: return "固定右侧" }
                }
                Text("自动布局优先使用侧边或下方留白；空间不足时画面居中。")
                    .font(.caption).foregroundColor(MonitorUI.secondary)
            }
            MonitorCard {
                settingToggle("示波器叠加在画面上", detail: "与画面位置独立设置。", isOn: $overlayScopes)
            }
        }
    }

    private func selectDensity(_ mode: MonitorDensity) {
        guard density != mode else { return }
        density = mode
        showPanel(nil)
    }

    private var colorControls: some View {
        Group {
            MonitorCard(title: "输入解释") {
                VStack(spacing: 4) {
                    ForEach(MonitorPreset.allCases, id: \.self) { preset in
                        Button { binding(\.preset).wrappedValue = preset } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(colorPresetLabel(preset)).font(.subheadline.weight(.medium))
                                    Text(colorPresetDetail(preset)).font(.caption).foregroundColor(MonitorUI.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: p.preset == preset ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(p.preset == preset ? MonitorUI.accent : MonitorUI.secondary)
                            }
                            .padding(.horizontal, 10).frame(minHeight: 52).contentShape(Rectangle())
                            .background(p.preset == preset ? MonitorUI.accent.opacity(0.12) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(p.preset == preset ? "已选" : "")
                    }
                }
            }
            if p.preset.isNLog {
                MonitorCard(title: "N-Log 预览") {
                    settingToggle("内置 N-Log 转 SDR 预览", detail: "只改变监看预览，不改变输入信号。", isOn: binding(\.nLogViewAssist))
                    MonitorSectionHeader(title: "码值解释", compact: true)
                    MonitorSegments(selection: binding(\.nLogCodeRange), options: MonitorLogCodeRange.allCases) {
                        switch $0 { case .decoded: return "按解码范围"; case .video: return "视频 64–940"; case .full: return "全 0–1023" }
                    }
                    Text("SeeMo 转码后的码值与原 HDMI 对应关系待真机校验。")
                        .font(.caption).foregroundColor(MonitorUI.warning)
                }
            }
            if p.preset == .nRawSDR || p.preset == .nRawNLog {
                MonitorCard(title: "N-RAW 内录") {
                    Text("相机内录 N-RAW，App 监看对应的 SDR 或 N-Log HDMI 画面。")
                        .font(.caption).foregroundColor(MonitorUI.secondary)
                    Text("Z6III 在此模式下最高输出 1080p。")
                        .font(.caption).foregroundColor(MonitorUI.secondary)
                }
            }
            MonitorCard(title: "输入元数据", compact: true) {
                Text(session.monitorColor?.description ?? "色域：未知\n传递函数：未知\n矩阵：未知\n范围：未知")
                    .font(.caption.monospacedDigit())
                Text("SeeMo 未提供可区分 SDR 和 N-Log 的输入标记。切换到 SDR 预设会关闭 LUT，并保留已选文件。")
                    .font(.caption).foregroundColor(MonitorUI.secondary)
            }
        }
    }

    private func colorPresetLabel(_ preset: MonitorPreset) -> String {
        switch preset {
        case .unknown: return "未知 · 未选择"
        case .rec709: return "SDR · Rec.709"
        case .rec601: return "SDR · 601 矩阵"
        case .nLog: return "N-Log · BT.2020"
        case .nRawSDR: return "N-RAW 内录 · SDR HDMI"
        case .nRawNLog: return "N-RAW 内录 · N-Log HDMI"
        }
    }

    private func colorPresetDetail(_ preset: MonitorPreset) -> String {
        switch preset {
        case .unknown: return "等待手动选择输入色彩"
        case .rec709: return "标准动态范围监看"
        case .rec601: return "使用 601 YCbCr 矩阵"
        case .nLog: return "N-Log 输入与 SDR 预览"
        case .nRawSDR: return "N-RAW 内录，HDMI 为 SDR"
        case .nRawNLog: return "N-RAW 内录，HDMI 为 N-Log"
        }
    }

    private func settingToggle(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.medium))
                if let detail { Text(detail).font(.caption).foregroundColor(MonitorUI.secondary) }
            }
        }.tint(MonitorUI.accent).frame(minHeight: 44)
    }

    private func settingsRow(_ title: String, icon: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium))
                    .foregroundColor(MonitorUI.secondary).frame(width: 28, height: 28)
                    .background(MonitorUI.border, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium))
                    Text(detail).font(.caption).foregroundColor(MonitorUI.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(MonitorUI.secondary)
            }.frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func aspectPicker(_ title: String, selection: Binding<MonitorAspect>) -> some View {
        Picker(title, selection: selection) {
            ForEach(MonitorAspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.menu).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private var compactLegend: some View {
        HStack(spacing: 4) {
            ForEach(FalseColorScale.bands.indices, id: \.self) { index in
                let band = FalseColorScale.bands[index]
                Color(red: band.rgb[0], green: band.rgb[1], blue: band.rgb[2])
                    .frame(width: 22, height: 6)
            }
        }.padding(.vertical, 4)
            .accessibilityLabel("伪色图例")
            .accessibilityHint("长按伪色或从更多设置查看区间")
    }
    private var lutControls: some View {
        VStack(alignment: .leading, spacing: MonitorUI.spacing) {
            MonitorCard(title: "导入与应用") {
                Button("导入 LUT") { importingLUT = true }
                    .buttonStyle(MonitorActionStyle(.primary)).disabled(session.lutLoading)
                if session.lutLoading { ProgressView("正在读取 LUT…").accessibilityLabel("正在读取 LUT，请稍候") }
                settingToggle("应用 LUT · 仅显示底图", isOn: binding(\.lutEnabled))
                    .disabled(!p.canApplyLUT && !p.lutEnabled)
            }
            if let entry = session.selectedLUTEntry {
                MonitorCard(title: "当前 LUT", status: "\(entry.dimension)³") {
                    Text(entry.name).lineLimit(lutNameExpanded ? nil : 1).truncationMode(.middle)
                        .accessibilityLabel("当前 LUT 文件完整名称：\(entry.name)")
                    if let title = entry.title { Text(title).font(.caption).foregroundColor(MonitorUI.secondary) }
                    Button(lutNameExpanded ? "收起文件名" : "查看完整文件名") { lutNameExpanded.toggle() }
                        .buttonStyle(MonitorActionStyle(.secondary))
                }
            } else {
                MonitorCard(title: "当前 LUT", status: "未选择", compact: true) {
                    Text("从内置尼康 LUT 或已导入文件中选择。").font(.caption).foregroundColor(MonitorUI.secondary)
                }
            }
            MonitorCard(title: "LUT 强度", status: "\(Int(p.lutStrength))%") {
                Slider(value: binding(\.lutStrength), in: 0...100, step: 1)
                    .tint(MonitorUI.accent).frame(minHeight: 44).disabled(p.lut == nil).accessibilityLabel("LUT 强度")
                HStack(spacing: 8) {
                    Button("关闭 LUT") { session.closeLUT() }
                        .buttonStyle(MonitorActionStyle(.secondary))
                    Button("恢复默认值") { session.closeLUT(); session.changeMonitor { $0.lutStrength = 100 } }
                        .buttonStyle(MonitorActionStyle(.secondary))
                }
            }
            MonitorCard(title: "内置尼康 N-Log LUT") {
                if !p.preset.isNLog {
                    Text("在输入色彩选择 N-Log 或 N-RAW 内录 · N-Log HDMI 后应用。")
                        .font(.caption).foregroundColor(MonitorUI.warning)
                }
                ForEach(MonitorLUTStore.nikonEntries) { entry in lutRow(entry) }
            }
            let imported = session.lutEntries.filter { !$0.isNikonNLog }
            if !imported.isEmpty {
                MonitorCard(title: "已导入 LUT") {
                    ForEach(imported) { entry in lutRow(entry) }
                }
            }
            if !session.lutFailure.isEmpty {
                MonitorCard(title: "LUT 读取错误") {
                    Label(session.lutFailure, systemImage: "exclamationmark.triangle.fill")
                        .lineLimit(lutErrorExpanded ? nil : 2).foregroundColor(MonitorUI.error)
                    Button(lutErrorExpanded ? "收起错误详情" : "展开错误详情") { lutErrorExpanded.toggle() }
                        .buttonStyle(MonitorActionStyle(.secondary))
                }
            }
            MonitorCard(compact: true) {
                Text("导入支持默认 DOMAIN 的 UTF-8 3D .cube，2–65 级网格，最大 16 MiB。")
                    .font(.caption).foregroundColor(MonitorUI.secondary)
                if p.preset.isNLog {
                    let note = p.lut?.requiresNLog == true
                        ? "尼康 LUT 直接读取 N-Log，强度控制从基础预览过渡到所选效果。"
                        : p.nLogViewAssist ? "导入 LUT 接在内置 SDR 预览转换之后。使用 N-Log 转换 LUT 时，可关闭内置转换。" : "导入 LUT 直接读取平坦 N-Log。"
                    Text(note).font(.caption).foregroundColor(MonitorUI.secondary)
                }
                Text("显示 LUT 只改变底图。峰值、曝光和图表使用显示转换前的全源信号。")
                    .font(.caption).foregroundColor(MonitorUI.secondary)
            }
        }
    }
    private func lutRow(_ entry: MonitorLUTStore.Entry) -> some View {
        let name = entry.isNikonNLog ? entry.title ?? entry.name : entry.name
        return Button { session.selectLUT(entry) } label: {
            HStack(spacing: 8) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(entry.dimension)³").font(.caption).foregroundColor(MonitorUI.secondary)
                Image(systemName: p.lut?.id == entry.id ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(p.lut?.id == entry.id ? MonitorUI.accent : MonitorUI.secondary)
            }.frame(minHeight: 44)
        }.buttonStyle(.plain).disabled(session.lutLoading)
            .accessibilityLabel("选择 LUT，\(name)，\(entry.dimension)级网格\(session.lastLUTID == entry.id.uuidString ? "，上次选择" : "")")
    }
    private var availability: some View {
        Label(p.preset == .unknown ? "请选择和相机 HDMI 色调一致的输入预设。" : !session.monitorVisible ? "收到画面后可用" : p.preset.isNLog ? "N-Log 信号百分比 · SDR 预览转换和 LUT 前" : "SDR 信号百分比 · 显示 LUT 前", systemImage: p.preset == .unknown || !session.monitorVisible ? "exclamationmark.circle" : "info.circle")
            .font(.caption).foregroundColor(p.preset == .unknown || !session.monitorVisible ? MonitorUI.warning : MonitorUI.secondary)
    }
    private var falseColorLegend: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(FalseColorScale.bands.indices, id: \.self) { i in
                let band = FalseColorScale.bands[i]
                HStack(spacing: 10) {
                    Color(red: band.rgb[0], green: band.rgb[1], blue: band.rgb[2])
                        .frame(width: 28, height: 12).clipShape(RoundedRectangle(cornerRadius: 3))
                    Text(band.label)
                    Spacer()
                }.frame(minHeight: 30)
            }
        }.font(.caption).accessibilityLabel("伪色信号区间")
    }
    private var framingOverlay: some View {
        Canvas { context, size in
            guard session.monitorVisible, let geometry = session.monitorGeometry,
                  abs(geometry.viewport.width - size.width) < 1,
                  abs(geometry.viewport.height - size.height) < 1 else { return }
            func rect(_ r: MonitorRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.width, height: r.height) }
            let screen = rect(geometry.screen)
            context.clip(to: Path(screen))
            if p.maskEnabled {
                if let guide = try? geometry.guide(aspect: p.mask) {
                    let inner = rect(guide).intersection(screen)
                    var path = Path(screen); path.addRect(inner)
                    context.fill(path, with: .color(.black.opacity(0.65)), style: FillStyle(eoFill: true))
                }
            }
            if p.centerGuide, let center = geometry.sourceToScreen(MonitorPoint(
                x: geometry.source.x + geometry.source.width/2,
                y: geometry.source.y + geometry.source.height/2
            )) {
                var cross = Path()
                cross.move(to: CGPoint(x: center.x-9, y: center.y)); cross.addLine(to: CGPoint(x: center.x+9, y: center.y))
                cross.move(to: CGPoint(x: center.x, y: center.y-9)); cross.addLine(to: CGPoint(x: center.x, y: center.y+9))
                context.stroke(cross, with: .color(.black.opacity(0.8)), lineWidth: 3)
                context.stroke(cross, with: .color(.white), lineWidth: 1)
            }
            for fraction in [p.safe90 ? 0.9 : 0, p.safe80 ? 0.8 : 0] where fraction > 0 {
                guard let guide = try? geometry.guide(aspect: p.guideAspect, fraction: fraction) else { continue }
                let box = rect(guide)
                context.stroke(Path(box), with: .color(.white), lineWidth: 1)
                let label = context.resolve(Text("\(Int(fraction*100))% · \(p.guideAspect.rawValue)").font(.caption).foregroundColor(.white))
                let size = label.measure(in: CGSize(width: geometry.safeBounds.width, height: geometry.safeBounds.height))
                let x = min(max(box.minX+4, geometry.safeBounds.x), geometry.safeBounds.maxX-size.width-8)
                let y = min(max(box.minY+4, geometry.safeBounds.y), geometry.safeBounds.maxY-size.height-8)
                context.fill(Path(CGRect(x: x, y: y, width: size.width+8, height: size.height+8)), with: .color(.black.opacity(0.88)))
                context.draw(label, at: CGPoint(x: x+4, y: y+4), anchor: .topLeading)
            }
        }
    }
    private var connectionDetails: some View {
        NavigationView {
            GeometryReader { area in
                ScrollView {
                    VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                        if area.size.width >= 620 && !sizeCategory.isAccessibilityCategory {
                            HStack(alignment: .top, spacing: MonitorUI.spacing) {
                                connectionStatusCard
                                connectionVideoCard
                            }
                        } else {
                            connectionStatusCard
                            connectionVideoCard
                        }
                        connectionDiagnostics
                        #if DEBUG && COLOR_VALIDATION
                        NavigationLink("数字色彩校验（研发）") {
                            ColorValidationScreen(validator: session.colorValidation) { connection = false }
                        }
                        #endif
                    }.frame(maxWidth: 980).padding(MonitorUI.inset).frame(maxWidth: .infinity)
                }
            }
            .background(MonitorUI.background.ignoresSafeArea())
            .navigationTitle("连接详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { connection = false }.foregroundColor(accent) }
        }
        .navigationViewStyle(.stack)
        .tint(accent)
    }

    private var connectionState: (text: String, color: Color) {
        if sdkInputLost { return ("HDMI 无信号", MonitorUI.warning) }
        if !session.monitorFailure.isEmpty { return ("连接异常", MonitorUI.error) }
        if session.busy { return (session.running ? "连接中" : "处理中", MonitorUI.accent) }
        if session.monitorVisible { return (session.live ? "画面更新中" : "画面已接入", MonitorUI.normal) }
        if session.accessoryConnected { return ("已连接 · 等待视频", MonitorUI.warning) }
        if session.running { return ("连接中", MonitorUI.accent) }
        return ("未连接", MonitorUI.secondary)
    }

    private var connectionStateDescription: String {
        if sdkInputLost {
            return session.status.isEmpty ? "SeeMo 附件已识别；请检查相机 HDMI 输出。" : session.status
        }
        if !session.monitorFailure.isEmpty { return session.status.isEmpty ? "请查看下方异常信息后重试连接。" : session.status }
        if session.busy { return "连接流程正在运行，完成前操作暂不可用。" }
        if session.monitorVisible { return "正在显示 SeeMo 输入画面。" }
        if session.accessoryConnected { return "已识别 SeeMo。打开相机后，监看会自动出图。" }
        if session.running { return "连接流程已启动，正在等待 SeeMo 回调。" }
        return "Nikon → HDMI → SeeMo → Lightning"
    }

    private var connectionStatusCard: some View {
        let state = connectionState
        return MonitorCard(title: "SeeMo 4K") {
            HStack(spacing: 7) {
                Circle().fill(state.color).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(state.text).font(.caption.weight(.semibold)).foregroundColor(state.color)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(state.color.opacity(0.13), in: Capsule())
            Text(connectionStateDescription).font(.caption).foregroundColor(MonitorUI.secondary).fixedSize(horizontal: false, vertical: true)
            if !session.monitorFailure.isEmpty {
                Text(session.monitorFailure).font(.caption).foregroundColor(state.color)
            }
            HStack(spacing: 8) {
                Button(session.running ? "停止监看" : "连接监看") {
                    if session.running { session.stop(reason: "operator-stop") } else { retry() }
                }.buttonStyle(MonitorActionStyle(session.running ? .destructive : .primary)).disabled(session.busy)
                if session.running {
                    Button("重试连接") { retry() }
                        .buttonStyle(MonitorActionStyle(session.monitorVisible ? .secondary : .primary)).disabled(session.busy)
                }
            }
        }
    }

    private var connectionVideoCard: some View {
        let video = session.connectionReadout
        return MonitorCard(title: "视频信号") {
            HStack(alignment: .top, spacing: 12) {
                MonitorMetric(label: "输入分辨率", value: video.resolution ?? "未知", prominent: true)
                MonitorMetric(label: "输入帧率", value: video.frameRate.map { "\($0) fps" } ?? "未知", prominent: true)
            }
            HStack(alignment: .top, spacing: 12) {
                MonitorMetric(label: "解码帧率", value: video.decodeRate.map { "\($0) fps" } ?? "未知")
                MonitorMetric(label: "显示帧率（GPU 完成）", value: video.displayRate.map { "\($0) fps" } ?? "未知")
            }
            HStack(alignment: .top, spacing: 12) {
                MonitorMetric(label: "编码", value: video.codec ?? "未知")
                MonitorMetric(label: "信号来源", value: connectionSignalLabel)
            }
        }
    }

    private var connectionSignalLabel: String {
        switch session.connectionReadout.signalSource {
        case "SDK-input-recovered": return "SDK 确认输入"
        case "SDK-input-lost": return "SDK 报告无信号"
        default: return "未知"
        }
    }

    private var connectionDiagnostics: some View {
        let diagnostics = session.connectionReadout.diagnostics
        let groups = sizeCategory.isAccessibilityCategory ? diagnostics.map { [$0] } : connectionDiagnosticGroups(diagnostics)
        return MonitorCard {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        HStack(alignment: .top, spacing: 18) {
                            ForEach(group) { row in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.label).foregroundColor(MonitorUI.secondary)
                                    Text(row.value).font(.system(.caption, design: .monospaced))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .combine)
                            }
                            if !sizeCategory.isAccessibilityCategory, group.count == 1,
                               let row = group.first, !connectionDiagnosticSpans(row) {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }.padding(.top, 8)
            } label: {
                Text("高级连接诊断").font(.system(size: 16, weight: .semibold))
            }
            if !session.warning.isEmpty { Text(session.warning).font(.caption).foregroundColor(MonitorUI.secondary) }
        }
    }

    private func connectionDiagnosticGroups(_ rows: [MonitorConnectionReadout.Row]) -> [[MonitorConnectionReadout.Row]] {
        var result: [[MonitorConnectionReadout.Row]] = []
        var pair: [MonitorConnectionReadout.Row] = []
        for row in rows {
            if connectionDiagnosticSpans(row) {
                if !pair.isEmpty { result.append(pair); pair.removeAll(keepingCapacity: true) }
                result.append([row])
            } else {
                pair.append(row)
                if pair.count == 2 { result.append(pair); pair.removeAll(keepingCapacity: true) }
            }
        }
        if !pair.isEmpty { result.append(pair) }
        return result
    }

    private func connectionDiagnosticSpans(_ row: MonitorConnectionReadout.Row) -> Bool {
        row.label.count > 15 || row.value.count > 42 || row.value.contains("\n")
    }
}

private struct MonitorAudioCard: View {
    let audio: MonitorAudioMeter
    let videoAvailable: Bool
    let compact: Bool

    var body: some View {
        if videoAvailable {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let levels = audio.levels(now: ProcessInfo.processInfo.systemUptime)?.channels ?? []
                if compact {
                    MonitorCard(compact: true) {
                        HStack(spacing: 8) {
                            MonitorSectionHeader(title: "AUDIO · dBFS", compact: true).fixedSize()
                            meter(levels)
                        }
                    }
                } else {
                    MonitorCard(title: "AUDIO · dBFS", compact: true) { meter(levels) }
                }
            }
        } else {
            MonitorCard(title: "AUDIO", compact: true) { unavailable }
        }
    }

    @ViewBuilder private func meter(_ levels: [Float]) -> some View {
        if levels.isEmpty {
            unavailable
        } else {
            VStack(spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    meterRow(channel: levels.count == 1 ? "M" : index == 0 ? "L" : "R", level: levels[index])
                }
            }
        }
    }

    private var unavailable: some View {
        HStack(spacing: 5) {
            Image(systemName: "waveform").foregroundColor(MonitorUI.secondary)
            Text("电平不可用").foregroundColor(MonitorUI.secondary)
            Spacer(minLength: 3)
            if videoAvailable, let format = audio.inputParameters, format.sampleRate > 0, format.channels > 0 {
                Text(String(format: "%g kHz · %d ch", Double(format.sampleRate)/1000, format.channels))
                    .monospacedDigit()
                    .accessibilityLabel("SDK 音频参数，\(format.sampleRate) 赫兹，\(format.channels) 声道")
            }
        }
        .font(.system(size: 11)).lineLimit(1).frame(minHeight: 15)
    }

    private func meterRow(channel: String, level: Float) -> some View {
        let dbFS = level.isFinite ? min(0, max(-60, level)) : -60
        let active = Int(((dbFS + 60) / 60 * 24).rounded(.up))
        return HStack(spacing: 5) {
            Text(channel).frame(width: 10, alignment: .leading).foregroundColor(MonitorUI.secondary)
            Canvas { context, size in
                let step = size.width / 24
                for index in 0..<24 {
                    let lit = index >= 22 ? MonitorUI.error : index >= 19 ? MonitorUI.warning : MonitorUI.normal
                    let segment = CGRect(x: CGFloat(index) * step, y: 0, width: max(0, step - 1), height: size.height)
                    context.fill(Path(segment), with: .color(index < active ? lit : MonitorUI.border))
                }
            }.frame(height: 6).accessibilityHidden(true)
            Text(dbFS <= -60 ? "≤−60" : String(format: "%.0f", dbFS))
                .frame(width: 28, alignment: .trailing).monospacedDigit()
        }.font(.system(size: 10))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(channel) 声道峰值 \(Int(dbFS.rounded())) dBFS")
    }
}

struct DecodedFrame {
    let image: CVPixelBuffer
    let token: StreamAdmission.Token
    let stamp: MediaStamp
    let id: UInt64
    let completed: Double
    #if DEBUG && COLOR_VALIDATION
    let colorValidationFormat: CMFormatDescription
    #endif
}

private final class SessionLog {
    let url: URL
    let session: String
    let epoch: UInt64
    private var handle: FileHandle?
    private var bytes = 0
    private(set) var warning = ""
    private var closed = false
    init(epoch: UInt64) throws {
        self.epoch = epoch; session = UUID().uuidString
        let root = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        guard let available, available >= StreamLimits.freeDiskBytes else { throw StreamError.invalid("日志空间不足或无法查询，拒绝新会话") }
        let folder = root.appendingPathComponent("Sessions").appendingPathComponent(session)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("events.jsonl")
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw StreamError.invalid("cannot create unique log") }
        handle = try FileHandle(forWritingTo: url)
    }
    func write(_ event: String, _ fields: [String: Any] = [:]) {
        guard !closed else { return }
        do {
            var row = fields
            row["schema"] = 1; row["session"] = session; row["epoch"] = epoch
            row["event"] = event; row["monotonic"] = ProcessInfo.processInfo.systemUptime
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])
            guard data.count <= 16_384 else { throw StreamError.invalid("event exceeds log row limit") }
            if bytes + data.count > StreamLimits.logBytes - 1024 {
                warning = "此会话的诊断日志已达 2 MiB 上限。"
                finish(reason: "log-limit"); return
            }
            try handle?.write(contentsOf: data); bytes += data.count
        } catch { warning = "日志写入失败：\(error)"; closed = true; try? handle?.close(); handle = nil }
    }
    func finish(reason: String) {
        guard !closed else { return }
        let row: [String: Any] = ["schema": 1, "session": session, "epoch": epoch, "event": "end", "monotonic": ProcessInfo.processInfo.systemUptime, "reason": reason]
        do {
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) + Data([10])
            try handle?.write(contentsOf: data); try handle?.synchronize(); try handle?.close()
        } catch { warning = "日志结束失败：\(error)" }
        closed = true; handle = nil
    }
    deinit { try? handle?.close() }
}

// One SDK owner, one serial processing queue, one latest decoded image. No second EASession.
final class MonitorSession: ObservableObject {
    #if DEBUG && COLOR_VALIDATION
    let colorValidation = ColorValidationLive()
    #endif
    @Published private(set) var monitorParameters = MonitorParameters()
    @Published var monitorVisible = false
    @Published var monitorFailure = ""
    @Published var toolFailure = ""
    @Published var parameterFailure = ""
    @Published var monitorGeometry: MonitorGeometry?
    @Published private(set) var sourceAspect: Double?
    @Published var monitorColor: MonitorColorInfo?
    @Published var statisticsSnapshot: MonitorStatisticsSnapshot?
    @Published var statisticsState = "暂无统计"
    @Published var statisticsMetrics = ""
    @Published var rendererMetrics = ""
    @Published private(set) var lutEntries = MonitorLUTStore.nikonEntries
    @Published private(set) var selectedLUTEntry: MonitorLUTStore.Entry?
    @Published private(set) var lutLoading = false
    @Published var lutFailure = ""
    private(set) var lastLUTID = UserDefaults.standard.string(forKey: "monitor.lastLUT")
    private let lutWork = DispatchQueue(label: "seemo.lut-files", qos: .userInitiated)
    private var lutRequest = UUID()
    private var lutLibraryLoaded = false
    func loadLUTLibrary() {
        guard !lutLibraryLoaded else { return }; lutLibraryLoaded = true
        let request = lutRequest
        lutLoading = true
        lutWork.async { [weak self] in
            let result = Result { try MonitorLUTStore.documents().entries() }
            DispatchQueue.main.async {
                guard let self else { return }; self.lutLoading = false
                switch result {
                case .success(let entries): self.lutEntries = MonitorLUTStore.nikonEntries + entries
                case .failure(let error): self.lutFailure = "无法读取 LUT 列表：\(error.localizedDescription)" }
                if self.lutRequest == request, let last = self.lutEntries.first(where: { $0.id.uuidString == self.lastLUTID }) {
                    self.requestLUT(url: nil, entry: last, enable: UserDefaults.standard.bool(forKey: "cine.lutEnabled"))
                }
            }
        }
    }
    func importLUT(_ url: URL) { requestLUT(url: url, entry: nil) }
    func selectLUT(_ entry: MonitorLUTStore.Entry) { requestLUT(url: nil, entry: entry) }
    private func requestLUT(url: URL?, entry: MonitorLUTStore.Entry?, enable: Bool = true) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !lutLoading else { return }
        let request = UUID(); lutRequest = request; lutLoading = true; lutFailure = ""
        lutWork.async { [weak self] in
            let result = Result { () throws -> (MonitorLUTStore.Entry, CubeLUT) in
                if let url { return try MonitorLUTStore.documents().importFile(url) }
                guard let entry else { throw MonitorError.invalid("未选择 LUT") }
                if entry.isNikonNLog { return (entry, try MonitorLUTStore.loadNikon(entry)) }
                return (entry, try MonitorLUTStore.documents().load(entry))
            }
            DispatchQueue.main.async {
                guard let self else { return }; self.lutLoading = false
                // An in-flight selection cannot undo a newer close/disable/toggle action.
                guard self.lutRequest == request else {
                    if case .success(let value) = result, !self.lutEntries.contains(where: { $0.id == value.0.id }) { self.lutEntries.append(value.0) }
                    return
                }
                switch result {
                case .success(let (entry, lut)):
                    self.changeMonitor {
                        $0.lut = lut
                        $0.lutEnabled = enable && !$0.preset.isSDR
                    }
                    guard self.monitorParameters.values.lut?.id == lut.id else { return }
                    self.selectedLUTEntry = entry; self.lastLUTID = entry.id.uuidString
                    UserDefaults.standard.set(entry.id.uuidString, forKey: "monitor.lastLUT")
                    if !self.lutEntries.contains(where: { $0.id == entry.id }) { self.lutEntries.append(entry) }
                case .failure(let error): self.lutFailure = "LUT 未更换：\(error.localizedDescription)；保留当前有效选择。"
                }
            }
        }
    }
    func closeLUT() { lutRequest = UUID(); changeMonitor { $0.lutEnabled = false } }
    var resumeStatistics: (() -> Void)?
    func clearStatistics() {
        dispatchPrecondition(condition: .onQueue(.main))
        if statisticsSnapshot != nil { statisticsSnapshot = nil }
        if !statisticsMetrics.isEmpty { statisticsMetrics = "" }
    }
    @Published var actualSpec = ""
    @Published var actualCodec = ""
    @Published var accessoryConnected = false
    @Published private(set) var connectionReadout = MonitorConnectionReadout()
    var invalidateMonitor: (() -> Void)?
    var invalidateMonitorParameters: (() -> Void)?
    private var renderJobs: UInt64 = 0
    private var completedJobs: UInt64 = 0
    private var submittedSources: UInt64 = 0
    private var highestSubmitted: UInt64 = 0
    private var lastSubmission = 0.0
    private var lastGPU = 0.0
    private var lastParameterVersion: UInt64 = 0
    private var currentParameterVersion: UInt64 = 0
    private var replacedJobs: UInt64 = 0
    private var renderHighWater = 0
    @Published var running = false
    @Published var busy = false
    @Published var live = false
    @Published var status = "未连接；连接 Nikon → HDMI → SeeMo → Lightning"
    @Published var warning = ""
    @Published var decoded: UInt64 = 0
    let admission = StreamAdmission()
    let audio = MonitorAudioMeter()
    private let work = DispatchQueue(label: "seemo.media", qos: .userInitiated)
    private let control = DispatchQueue(label: "seemo.control")
    private let events = DispatchSemaphore(value: 32)
    private let controlEvents = DispatchSemaphore(value: 16)
    private let frameLock = NSLock()
    private var latest: DecodedFrame?
    private var enqueued: UInt64 = 0
    private var lastEnqueued: DecodedFrame?
    private var lastDisplayTime: Double = 0
    private var bc: BCusb01?
    private var assist: BCusb01Assist?
    private var listener: BCRtmsListener?
    private var stateListener: BCStateListener?
    // SDK control owns writes; the main queue checks for late success before restarting.
    private let stationLock = NSLock()
    private var station: BCRtmsStation?
    private var connectedStation: BCRtmsStation? {
        get { stationLock.withLock { station } }
        set { stationLock.withLock { station = newValue } }
    }
    // Accessed only on the serial SDK control queue.
    private var rtmsStarted = false
    private var hardwareJoined = false
    private var missingStationChecks = 0
    private var monitoringRequested = false
    private var startupRetryUsed = false
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0
    private var parser = AnnexBParser()
    private var assembler = H264Assembler()
    private var codec: Int32?
    private var input: [String: Any] = [:]
    private var lastLoggedInput: VideoInputParameters?
    private var signalSource = "unknown; no valid-signal event yet"
    private var connection = "等待附件 / 权限 / 信号"
    private var pipeline = "等待 BCVideoParam、H.264 参数集与图像边界"
    private var decoder: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: [Data] = []
    private var log: SessionLog?
    private var timer: DispatchSourceTimer?
    private var decodedCount: UInt64 = 0
    private var frameID: UInt64 = 0
    private var nalCounts: [Int: Int] = [:]
    private var deviceQueriesIssued = false
    private var errors = 0
    private var previousCounts: (Double, Int, UInt64, UInt64)?

    func changeMonitor(_ edit: (inout MonitorParameters.Values) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        var candidate = monitorParameters.values; edit(&candidate)
        do {
            var next = monitorParameters; try next.update(candidate)
            guard next.version != monitorParameters.version else { return }
            candidate = next.values
            let switchedToSDR = candidate.preset.isSDR && candidate.preset != monitorParameters.values.preset
            if candidate.lutEnabled != monitorParameters.values.lutEnabled || switchedToSDR {
                UserDefaults.standard.set(candidate.lutEnabled, forKey: "cine.lutEnabled")
            }
            if candidate.lutEnabled != monitorParameters.values.lutEnabled || candidate.lut?.id != monitorParameters.values.lut?.id { lutRequest = UUID() }
            // Reject older jobs and redraw the current source without flashing black while adjusting a tool.
            invalidateMonitorParameters?()
            frameLock.lock(); currentParameterVersion = next.version; frameLock.unlock()
            if live { live = false }; parameterFailure = ""; toolFailure = ""
            monitorParameters = next
            let state = admission.snapshot()
            let fields: [String: Any] = ["parameterVersion": next.version, "preset": candidate.preset.rawValue,
                "nLogViewAssist": candidate.nLogViewAssist, "nLogCodeRange": candidate.nLogCodeRange.rawValue,
                "peakEnabled": candidate.peakEnabled, "zebraEnabled": candidate.zebraEnabled,
                "falseColorEnabled": candidate.falseColorEnabled, "histogramEnabled": candidate.histogramEnabled,
                "waveformEnabled": candidate.waveformEnabled, "vectorscopeEnabled": candidate.vectorscopeEnabled, "lutEnabled": candidate.lutEnabled,
                "lutID": candidate.lut?.id.uuidString ?? "none", "zoom": candidate.zoom,
                "maskEnabled": candidate.maskEnabled,
                "safe80": candidate.safe80, "safe90": candidate.safe90,
                "running": running, "revision": state.revision,
                "source": "accepted UI parameters; awaiting current-version GPU/statistics completion"]
            event(state.epoch) { [weak self] in self?.log?.write("monitor-parameters", fields) }
        } catch { parameterFailure = "参数未应用：\(error)；保留上次有效配置。" }
    }
    func restorePicture() { changeMonitor { $0.zoom = 1; $0.pan = .zero } }
    func disableAssists() { lutRequest = UUID(); changeMonitor { $0.zoom = 1; $0.pan = .zero; $0.maskEnabled = false; $0.safe80 = false; $0.safe90 = false; $0.centerGuide = false; $0.peakEnabled = false; $0.zebraEnabled = false; $0.falseColorEnabled = false; $0.histogramEnabled = false; $0.waveformEnabled = false; $0.vectorscopeEnabled = false; $0.lutEnabled = false } }
    private func clearMonitor() {
        if Thread.isMainThread { invalidateMonitor?() }
        else { DispatchQueue.main.async { [weak self] in self?.invalidateMonitor?() } }
    }

    func activateMonitoring() {
        monitoringRequested = true
        startupRetryUsed = false
        startIfRequested()
    }

    func retryConnection() {
        guard !busy else { return }
        monitoringRequested = true
        startupRetryUsed = false
        if running { stop(reason: "operator-retry", resumeMonitoring: true) }
        else { startIfRequested() }
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active {
            startIfRequested()
        } else if phase == .background {
            startupRetryUsed = false
            stop(reason: "background", resumeMonitoring: true)
        }
    }

    private func startIfRequested() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard monitoringRequested, UIApplication.shared.applicationState == .active, !busy, !running else { return }
        connectionReadout = MonitorConnectionReadout()
        busy = true
        let manager = BCManager.shareInstance()
        // Keep the proven vendor-demo path until the registered uit03 mapping is confirmed.
        guard let module = manager.getBCModule(withName: "uit02") as? BCusb01,
              let helper = manager.getBCAssistModule(withName: "uit02", autoStart: false) as? BCusb01Assist else {
            busy = false; status = "SDK uit02 产品不匹配"; return
        }
        bc = module; assist = helper
        let accessories: [[String: String]] = registeredAccessories().prefix(4).map { accessory in
                ["name": String(accessory.name.prefix(128)), "manufacturer": String(accessory.manufacturer.prefix(128)),
                 "model": String(accessory.modelNumber.prefix(128)), "firmwareRevision": String(accessory.firmwareRevision.prefix(128)),
                 "hardwareRevision": String(accessory.hardwareRevision.prefix(128)), "protocol": "com.accsoon.rtmsu"]
            }
        let value = admission.start(); epoch = value
        audio.begin(epoch: value)
        running = true; live = false; decoded = 0; monitorFailure = ""; monitorColor = nil
        accessoryConnected = !accessories.isEmpty; actualSpec = ""; actualCodec = ""; sourceAspect = nil
        clearStatistics(); statisticsState = "暂无统计"; rendererMetrics = "等待本会话首个GPU完成"
        work.async { [weak self] in
            guard let self else { return }
            self.log = try? SessionLog(epoch: value)
            self.codec = nil; self.input = [:]; self.lastLoggedInput = nil; self.errors = 0; self.decodedCount = 0; self.frameID = 0
            self.nalCounts = [:]; self.deviceQueriesIssued = false
            self.signalSource = "unknown; no valid-signal event yet"; self.previousCounts = nil
            self.connection = "等待 SeeMo 接入"
            self.frameLock.lock(); self.enqueued = 0; self.lastEnqueued = nil; self.lastDisplayTime = 0
            self.renderJobs = 0; self.completedJobs = 0; self.submittedSources = 0; self.highestSubmitted = 0
            self.lastSubmission = 0; self.lastGPU = 0; self.lastParameterVersion = 0
            self.replacedJobs = 0; self.renderHighWater = 0; self.frameLock.unlock()
            self.resetPipeline()
            let versions = ["ACNBaseFoundation", "ACNBasicCommunication"].map { name -> String in
                let bundle = Bundle(path: Bundle.main.privateFrameworksPath.map { $0 + "/\(name).framework" } ?? "")
                return "\(name):\(bundle?.infoDictionary?["CFBundleShortVersionString"] ?? "unknown")/\(bundle?.infoDictionary?["CFBundleVersion"] ?? "unknown")"
            }
            self.log?.write("start", ["module": "uit02", "moduleSource": "vendor demo; EAAccessory uit03 mapping unresolved", "sdk": versions, "os": UIDevice.current.systemVersion, "ptsUnit": "unknown", "formatSupport": "H264/Annex-B with checked picture boundaries", "dateUTC": ISO8601DateFormatter().string(from: Date())])
            self.log?.write("accessories", ["source": "EAAccessory; registration values, not queryProductInfo", "devices": accessories])
            self.startStats(module, epoch: value)
            self.control.async { [weak self] in self?.connect(module, helper: helper, epoch: value, accessoryPresent: !accessories.isEmpty) }
        }
    }

    private func registeredAccessories() -> [EAAccessory] {
        EAAccessoryManager.shared().connectedAccessories.filter { $0.isConnected && $0.protocolStrings.contains("com.accsoon.rtmsu") }
    }

    private func startRtmsIfNeeded(_ module: BCCommon, epoch value: UInt64, source: String) {
        dispatchPrecondition(condition: .onQueue(control))
        guard admission.isActive(value), !rtmsStarted else { return }
        let accepted = module.startRtms(); rtmsStarted = accepted
        event(value) { [weak self] in self?.log?.write("start-rtms", ["accepted": accepted, "source": source]) }
    }

    private func connectStation(_ station: BCRtmsStation, using module: BCCommon, epoch value: UInt64) {
        dispatchPrecondition(condition: .onQueue(control))
        guard admission.isActive(value), connectedStation == nil, !station.mediaGroups.isEmpty else { return }
        let accepted = module.connRtmsStation(station, groupIndex: 0)
        if accepted { connectedStation = station }
        event(value) { [weak self] in
            self?.connection = accepted ? "等待相机 HDMI 信号" : "正在重试 SeeMo 站点连接"
            self?.log?.write("station", ["group": 0, "accepted": accepted])
        }
    }

    private func pollConnection(_ module: BCusb01, epoch value: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.admission.isActive(value), !self.busy,
                  UIApplication.shared.applicationState == .active else { return }
            let registered = !self.registeredAccessories().isEmpty
            if registered && !self.accessoryConnected { self.accessoryConnected = true }
            self.controlEvent(value) { [weak self] in
                guard let self, self.connectedStation == nil else { return }
                guard registered || self.hardwareJoined else {
                    self.missingStationChecks = 0
                    return
                }
                // Once RTMS is running, keep checking for delayed discovery after the restart budget is spent.
                if module.state.rawValue == 1 {
                    if self.missingStationChecks < 4 {
                        self.startRtmsIfNeeded(module, epoch: value, source: "registered-accessory")
                    }
                    if self.rtmsStarted {
                        self.connectedStation = module.getConnStation().first
                        if self.connectedStation == nil,
                           let station = module.getDiscoveryStation().first(where: { !$0.mediaGroups.isEmpty }) {
                            self.connectStation(station, using: module, epoch: value)
                        }
                    }
                }
                // An attached station may wait normally for the camera.
                guard self.connectedStation == nil, self.missingStationChecks < 4 else { return }
                self.missingStationChecks += 1
                if self.missingStationChecks == 4 {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.admission.isActive(value), !self.busy,
                              self.connectedStation == nil, self.admission.snapshot().signal != true else { return }
                        guard UIApplication.shared.applicationState == .active else {
                            self.controlEvent(value) { [weak self] in self?.missingStationChecks = 0 }
                            return
                        }
                        if self.startupRetryUsed {
                            self.monitorFailure = "已识别 SeeMo，但尚未建立视频连接。请检查 SeeMo 后重试。"
                        } else {
                            self.startupRetryUsed = true
                            self.stop(reason: "startup-retry", resumeMonitoring: true)
                        }
                    }
                }
            }
        }
    }

    private func connect(_ module: BCusb01, helper: BCusb01Assist, epoch value: UInt64, accessoryPresent: Bool) {
        guard admission.isActive(value) else { return }
        let rtms = BCRtmsListener()
        rtms.onNewStaHandler = { [weak self] bc, station in
            self?.controlEvent(value) { [weak self] in
                self?.connectStation(station, using: bc, epoch: value)
            }
        }
        rtms.videoDataHandler = { [weak self] _, station, group, stream, video, description in
            guard let self, group == 0, stream == 0, self.admission.isActive(value),
                  let meta = description as? BCRtmsVideoDescp else { return }
            let state = station.state
            switch state {
            case .inputSignalNormal, .inputSignalLost:
                let valid = state == .inputSignalNormal
                let source = valid ? "SDK-input-recovered" : "SDK-input-lost"
                if self.signal(valid, source: source, epoch: value, onlyOnSignalChange: true) {
                    self.event(value) { [weak self] in
                        self?.log?.write("input-station-state", ["valid": valid, "state": state.rawValue])
                    }
                }
                guard valid else { return }
            default:
                // The SDK can deliver its own picture before it detects a real HDMI input.
                return
            }
            guard let token = self.admission.reserve(bytes: video.length, epoch: value) else { self.scheduleRecovery(value); return }
            let stamp = MediaStamp(rawPTS: SMRawPTS(meta), flipped: SMPTSFlipped(meta), received: ProcessInfo.processInfo.systemUptime)
            let width = SMWidth(meta), height = SMHeight(meta)
            // Force an independent copy of the mutable SDK storage before returning.
            let owned = Data(bytes: video.bytes, count: video.length)
            self.work.async { [weak self] in
                guard let self else { return }
                defer { self.admission.release(token) }
                guard self.admission.accepts(token) else { return }
                self.receive(owned, stamp: stamp, token: token, width: width, height: height)
            }
        }
        rtms.onVideoParamChangedHandler = { [weak self] _, _, group, stream, _, new in
            guard group == 0, stream == 0 else { return }
            guard let self, self.admission.isActive(value) else { return }
            let input = VideoInputParameters(width: new.wid, height: new.hei, fps: new.fps, decimal: new.fpsHasDecimal, showFPS: new.showFPS, codec: new.codecType.rawValue)
            guard self.admission.setVideoInput(input, epoch: value) else { return }
            self.audio.invalidate(epoch: value)
            self.scheduleRecovery(value)
        }
        // SeeMo 4K publishes HDMI audio on stream 1; video uses stream 0.
        rtms.audioDataHandler = { [weak self] _, _, group, stream, bytes, _ in
            guard group == 0, stream == 1, let self, self.admission.isActive(value) else { return }
            self.audio.receive(bytes, epoch: value, received: ProcessInfo.processInfo.systemUptime)
        }
        rtms.onAudioParamChangedHandler = { [weak self] _, _, group, stream, _, new in
            guard group == 0, stream == 1, let self, self.admission.isActive(value) else { return }
            let parameters = CameraAudioParameters(codec: new.codecType.rawValue, sampleRate: new.sampleRate, channels: new.channelNum, channelBits: new.channelBit, samplesPerPacket: new.onePacketSampleNum)
            if self.audio.update(parameters, epoch: value) {
                self.event(value) { [weak self] in self?.log?.write("audio-param", parameters.fields) }
            }
        }
        rtms.onInputMediaSignalLostHandler = { [weak self] _, _, index in
            self?.event(value) { self?.log?.write("input-signal-callback", ["valid": false, "source": "SDK-input-lost", "signalIdx": index]) }
            self?.signal(false, source: "SDK-input-lost", epoch: value, onlyOnSignalChange: true)
        }
        rtms.onInputMediaSignalRecoveryHandler = { [weak self] _, _, index in
            self?.event(value) { self?.log?.write("input-signal-callback", ["valid": true, "source": "SDK-input-recovered", "signalIdx": index]) }
            self?.signal(true, source: "SDK-input-recovered", epoch: value, onlyOnSignalChange: true)
        }
        rtms.onMediaDropHandler = { [weak self] _, _, _, _, count in
            guard let self, self.admission.isActive(value) else { return }
            self.audio.invalidate(epoch: value)
            self.admission.discontinuity(value, reason: "SDK-media-drop:\(count)")
            self.scheduleRecovery(value)
        }
        rtms.onStaDisconnHandler = { [weak self] _, _, code in
            self?.signal(false, source: "station-disconnect:\(code)", epoch: value, clearInput: true)
            self?.controlEvent(value) { [weak self] in self?.connectedStation = nil }
        }
        let state = BCStateListener()
        state.onHardwareLayerChangedHandler = { [weak self] bc, joined in
            if !joined { self?.signal(false, source: "hardware-detached", epoch: value, clearInput: true) }
            self?.event(value) {
                self?.connection = joined ? "已识别 SeeMo，等待相机 HDMI 信号" : "SeeMo 已断开"
                self?.log?.write("hardware", ["joined": joined])
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.admission.isActive(value) else { return }
                self.accessoryConnected = joined
            }
            self?.controlEvent(value) { [weak self] in
                guard let self, self.admission.isActive(value) else { return }
                self.hardwareJoined = joined
                self.missingStationChecks = 0
                if joined && !self.rtmsStarted {
                    self.startRtmsIfNeeded(bc, epoch: value, source: "SDK-hardware-joined")
                } else if !joined {
                    self.connectedStation = nil
                    if self.rtmsStarted { bc.stopRtms(); self.rtmsStarted = false }
                }
            }
        }
        state.onConnStationHandler = { [weak self] _, station in
            self?.controlEvent(value) { [weak self] in self?.connectedStation = station }
            self?.event(value) {
                self?.connection = "站点已连接"
                self?.log?.write("station-connected")
                self?.query(helper, epoch: value)
            }
        }
        state.onDisconnStationHandler = { [weak self] _, _ in
            self?.signal(false, source: "station-disconnected", epoch: value, clearInput: true)
            self?.controlEvent(value) { [weak self] in self?.connectedStation = nil }
            self?.event(value) { self?.connection = "站点已断开"; self?.log?.write("station-disconnected") }
        }
        state.onWorkStateChangedHandler = { [weak self] _, old, new in
            self?.event(value) { self?.log?.write("sdk-state", ["old": old, "new": new]) }
            if new == 2 || new == 0 { self?.signal(false, source: new == 2 ? "SDK-fatal-error; retry" : "SDK-idle", epoch: value, clearInput: true) }
        }
        listener = rtms; stateListener = state
        module.setRtmsListener(rtms); module.add(state)
        let accepted = module.start()
        // SDK start may succeed without another USB-join event for an already connected SeeMo.
        if accepted && accessoryPresent && module.state.rawValue == 1 {
            startRtmsIfNeeded(module, epoch: value, source: "existing-accessory-at-start")
        }
        event(value) { [weak self] in self?.log?.write("sdk-start", ["accepted": accepted]); if !accepted { self?.connection = "SDK start 失败；检查产品与权限" } }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.epoch == value, self.running, self.admission.isActive(value) else { return }
            self.busy = false
            if !accepted { self.monitorFailure = "画面不可用：连接请求失败。检查连接后重试。" }
        }
    }

    private func query(_ helper: BCusb01Assist, epoch value: UInt64) {
        dispatchPrecondition(condition: .onQueue(work))
        guard !deviceQueriesIssued else { return }
        deviceQueriesIssued = true
        // Match the vendor demo's main-thread query path, once media is available.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.admission.isActive(value) else { return }
            let product = helper.queryProductInfo { [weak self] success, type, version in
                self?.event(value) { self?.log?.write("product", ["success": success, "typeRaw": type.rawValue, "firmwareRaw": version, "meaning": success ? "raw SDK value; verify vendor mapping" : "unknown"]) }
            }
            let bitrate = helper.queryBitrate { [weak self] success, kbps in
                self?.event(value) { self?.log?.write("bitrate", ["success": success, "rawKbps": kbps, "source": "BCusb01Assist.queryBitrate"]) }
            }
            self.event(value) { [weak self] in self?.log?.write("query-issued", ["productAccepted": product, "bitrateAccepted": bitrate, "thread": "main"]) }
        }
    }

    private func event(_ value: UInt64, _ block: @escaping () -> Void) {
        guard admission.isActive(value), events.wait(timeout: .now()) == .success else { return }
        work.async { [weak self] in
            guard let self else { return }
            defer { self.events.signal() }
            guard self.admission.isActive(value) else { return }
            block()
        }
    }

    private func controlEvent(_ value: UInt64, _ block: @escaping () -> Void) {
        guard admission.isActive(value) else { return }
        guard controlEvents.wait(timeout: .now()) == .success else {
            admission.discontinuity(value, signal: false, source: "SDK-control-overload; retry", reason: "SDK-control-overload", clearInput: true)
            audio.clearFormat(epoch: value); scheduleRecovery(value); return
        }
        control.async { [weak self] in
            guard let self else { return }
            defer { self.controlEvents.signal() }
            guard self.admission.isActive(value) else { return }; block()
        }
    }

    @discardableResult
    private func signal(_ valid: Bool, source: String, epoch value: UInt64, clearInput: Bool = false, onlyOnSignalChange: Bool = false) -> Bool {
        guard admission.discontinuity(value, signal: valid, source: source, reason: source, clearInput: clearInput,
                                      onlyOnSignalChange: onlyOnSignalChange) else { return false }
        if clearInput { audio.clearFormat(epoch: value) }
        else if !valid {
            audio.invalidate(epoch: value)
        }
        if !valid && source != "SDK-input-lost" {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.admission.isActive(value), self.admission.snapshot().signal == false else { return }
                self.monitorFailure = "SeeMo 连接已中断。"
            }
        }
        scheduleRecovery(value)
        return true
    }
    private func scheduleRecovery(_ value: UInt64) {
        guard admission.scheduleRecovery(value) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.admission.isActive(value) else { return }
            self.clearMonitor()
        }
        work.async { [weak self] in
            guard let self else { return }
            self.admission.drainRecovery(value)
            guard self.admission.isActive(value) else { return }
            self.reconcileRecovery(); self.stats(epoch: value)
        }
    }
    private func reconcileRecovery() {
        guard revision != admission.snapshot().revision else { return }
        let state = admission.recoverySnapshot()
        input = state.input?.fields ?? [:]; codec = state.input?.codec; signalSource = state.source
        resetPipeline(targetRevision: state.revision)
        log?.write("resync", ["reason": state.reason, "inputCachedExpectation": input, "currentFormatConfirmed": false])
        if let signal = state.signal { log?.write("signal", ["valid": signal, "source": state.source]) }
        if let current = state.input, current != lastLoggedInput {
            log?.write("video-param", input)
            lastLoggedInput = current
            if let assist { query(assist, epoch: epoch) }
        } else if state.input == nil { lastLoggedInput = nil }
    }
    private func resetPipeline(targetRevision: UInt64? = nil) {
        revision = targetRevision ?? admission.snapshot().revision
        parser = AnnexBParser(); assembler = H264Assembler()
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil; format = nil; parameters = []
        frameLock.lock(); latest = nil; frameLock.unlock()
        pipeline = "等待 H.264 参数集、Annex-B 和随机访问图像"
    }

    private func receive(_ bytes: Data, stamp: MediaStamp, token: StreamAdmission.Token, width: Int32, height: Int32) {
        reconcileRecovery()
        guard revision == token.revision, admission.accepts(token) else { return }
        guard codec == 96 else { pipeline = "不支持/等待编码确认：BCVideoParam raw=\(codec.map(String.init) ?? "未知")；仅探测 H.264(96)"; return }
        guard let inputWidth = input["width"] as? Int32, let inputHeight = input["height"] as? Int32,
              inputWidth > 0, inputWidth <= 4096, inputHeight > 0, inputHeight <= 2160,
              width == inputWidth, height == inputHeight else { pipeline = "等待当前回调尺寸与 SDK 参数一致；不使用旧格式"; return }
        guard admission.snapshot().signal != false else { pipeline = "输入无信号；内置画面不会标为实时"; return }
        do {
            for nal in try parser.feed(bytes, stamp: stamp) {
                let type = Int(nal.bytes.first.map { $0 & 0x1f } ?? 0)
                nalCounts[type, default: 0] += 1
                if let accessUnit = try assembler.consume(nal) { try decode(accessUnit, token: token) }
            }
            if assembler.sps == nil || assembler.pps == nil { pipeline = "已收 Annex-B；等待完整 SPS/PPS；不猜测参数集" }
            else if decodedCount == 0 { pipeline = "已收参数集；等待可验证的 H.264 随机访问图像与边界" }
        } catch {
            errors += 1
            if errors <= 8 { log?.write("error", ["reason": String(describing: error)]) }
            admission.discontinuity(token.epoch, reason: String(describing: error)); reconcileRecovery(); pipeline = String(describing: error)
        }
    }

    private func decode(_ unit: H264AccessUnit, token: StreamAdmission.Token) throws {
        guard admission.accepts(token) else { return }
        if parameters != [unit.sps, unit.pps] {
            if let decoder { VTDecompressionSessionInvalidate(decoder) }
            decoder = nil; format = nil
            let status = unit.sps.withUnsafeBytes { sps in unit.pps.withUnsafeBytes { pps in
                let pointers = [sps.bindMemory(to: UInt8.self).baseAddress!, pps.bindMemory(to: UInt8.self).baseAddress!]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: [unit.sps.count, unit.pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            } }
            guard status == noErr, let format else { throw StreamError.invalid("H.264 parameter format error \(status)") }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            let presentation = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: false, useCleanAperture: true)
            guard matchesVideoGeometry(codedWidth: Int(dimensions.width), codedHeight: Int(dimensions.height), presentationWidth: presentation.width, presentationHeight: presentation.height,
                                       sdkWidth: Int(input["width"] as? Int32 ?? 0), sdkHeight: Int(input["height"] as? Int32 ?? 0)) else {
                throw StreamError.invalid("SPS presentation dimensions disagree with BCVideoParam or exceed UHD limit")
            }
            var specification: [CFString: Any] = [:]
            if #available(iOS 17, *) { specification[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true }
            let create = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: specification as CFDictionary, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, outputCallback: nil, decompressionSessionOut: &decoder)
            guard create == noErr else { throw StreamError.invalid("decoder create error \(create)") }
            parameters = [unit.sps, unit.pps]
            admission.confirmInput(token)
            log?.write("decoder-format", ["width": presentation.width, "height": presentation.height, "codedWidth": dimensions.width, "codedHeight": dimensions.height, "source": "H264-SPS/CoreMedia", "framing": assembler.boundaryDescription, "codec": "H264", "inputBitDepth": "unknown; output pixel format is not input evidence", "hardware": "required on iOS17+; system default on older iOS"])
        }
        guard let decoder, let format else { throw StreamError.invalid("decoder missing") }
        let data = unit.lengthPrefixed
        var block: CMBlockBuffer?
        let allocate = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block)
        guard allocate == noErr, let block else { throw StreamError.invalid("block allocate \(allocate)") }
        let copied = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
        guard copied == noErr else { throw StreamError.invalid("owned sample copy \(copied)") }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: unit.stamp.received, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = data.count
        let ready = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard ready == noErr, let sample else { throw StreamError.invalid("sample create \(ready)") }
        frameID += 1
        let id = frameID
        var output: CVPixelBuffer?
        var outputStatus: OSStatus = noErr
        // Both flags clear: official API guarantees completion before return. At most ONE decode in flight.
        let result = VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            outputStatus = status; output = image // Strong reference survives callback, never modify pixels.
        }
        guard result == noErr, outputStatus == noErr, let output else { throw StreamError.invalid("decode \(result)/\(outputStatus), no output") }
        guard admission.accepts(token) else { return }
        decodedCount += 1
        #if DEBUG && COLOR_VALIDATION
        let frame = DecodedFrame(image: output, token: token, stamp: unit.stamp, id: id,
                                 completed: ProcessInfo.processInfo.systemUptime, colorValidationFormat: format)
        #else
        let frame = DecodedFrame(image: output, token: token, stamp: unit.stamp, id: id, completed: ProcessInfo.processInfo.systemUptime)
        #endif
        frameLock.lock(); latest = frame; frameLock.unlock()
        pipeline = "H.264 解码 · \(assembler.boundaryDescription)"
    }

    func takeFrame() -> DecodedFrame? {
        frameLock.lock(); defer { frameLock.unlock() }
        let frame = latest; latest = nil; return frame
    }
    func monitorSubmitted(_ frame: DecodedFrame) {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard admission.acceptsForDisplay(frame.token) else { return }
        renderJobs &+= 1
        if frame.id > highestSubmitted { submittedSources &+= 1; highestSubmitted = frame.id }
    }
    func monitorCompleted(_ frame: DecodedFrame, version: UInt64, submitted: Double, completed: Double, gpuDuration: Double,
                          counters: (replaced: UInt64, highWater: Int), geometry: MonitorGeometry, color: MonitorColorInfo) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard admission.acceptsForDisplay(frame.token), running, monitorParameters.version == version else { return }
        frameLock.lock()
        completedJobs &+= 1
        if frame.id > (lastEnqueued?.id ?? 0) { enqueued &+= 1 }
        lastEnqueued = frame; lastDisplayTime = completed; lastSubmission = submitted; lastGPU = gpuDuration
        lastParameterVersion = version; replacedJobs = counters.replaced; renderHighWater = counters.highWater
        frameLock.unlock()
        let aspect = geometry.source.width / geometry.source.height
        if sourceAspect != aspect { sourceAspect = aspect }
        if monitorGeometry != geometry { monitorGeometry = geometry }
        if monitorColor != color { monitorColor = color }
        if !monitorFailure.isEmpty { monitorFailure = "" }
    }
    func displayFailed(_ message: String, frame: DecodedFrame? = nil, version: UInt64? = nil) {
        var fields: [String: Any] = ["reason": message, "source": "Metal/CoreImage; command not counted successful"]
        if let frame { fields["frameID"] = frame.id; fields["frameEpoch"] = frame.token.epoch; fields["frameRevision"] = frame.token.revision; fields["receivedMonotonic"] = frame.stamp.received; fields["decodedMonotonic"] = frame.completed }
        if let version { fields["parameterVersion"] = version }
        event(epoch) { [weak self] in self?.log?.write("render-error", fields) }
        admission.discontinuity(epoch, reason: "display-error:\(message)")
        scheduleRecovery(epoch)
    }
    private func startStats(_ module: BCusb01, epoch value: UInt64) {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            self?.stats(epoch: value)
            self?.pollConnection(module, epoch: value)
        }
        self.timer = timer; timer.resume()
    }
    private func stats(epoch value: UInt64) {
        guard admission.isActive(value) else { return }
        let snapshot = admission.snapshot()
        let recovery = admission.recoverySnapshot()
        frameLock.lock()
        let displayed = enqueued, last = lastEnqueued, displayTime = lastDisplayTime
        let jobs = renderJobs, completed = completedJobs, sources = submittedSources, submitted = lastSubmission, gpu = lastGPU, parameterVersion = lastParameterVersion, expectedVersion = currentParameterVersion, replacements = replacedJobs, renderCapacity = renderHighWater
        frameLock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        var receiveRate: Double?
        var decodeRate: Double?
        var displayRate: Double?
        if let previous = previousCounts {
            let seconds = max(0.001, now - previous.0)
            let received = Double(snapshot.received - previous.1)/seconds
            let decoded = Double(decodedCount - previous.2)/seconds
            let gpuCompleted = Double(displayed - previous.3)/seconds
            receiveRate = received
            decodeRate = decoded
            displayRate = gpuCompleted
        }
        previousCounts = (now, snapshot.received, decodedCount, displayed)
        let isLive = parameterVersion == expectedVersion && last.map {
            admission.acceptsForDisplay($0.token) && MonitorFreshness.completed(received: $0.stamp.received, submitted: submitted, completed: displayTime, now: now)
        } == true
        var row: [String: Any] = ["received": snapshot.received, "decoded": decodedCount, "displayed": displayed, "displaySource": "gpu-command-completed; physical display requires witness", "signalValid": snapshot.signal.map { $0 as Any } ?? "unknown", "signalSource": signalSource, "live": isLive, "input": input, "rejected": snapshot.rejected, "highPackets": snapshot.packets, "highBytes": snapshot.bytes, "revision": snapshot.revision, "pipeline": pipeline]
        row["renderJobsSubmitted"] = jobs; row["renderJobsCompleted"] = completed; row["uniqueSourcesSubmitted"] = sources
        row["parameterVersion"] = parameterVersion; row["renderReplaced"] = replacements; row["renderHighWater"] = renderCapacity
        row["currentParameterVersion"] = expectedVersion
        let hasGPUCompletion = completed > 0 && last != nil
        row["hasGPUCompletion"] = hasGPUCompletion
        row["gpuMeasurementState"] = hasGPUCompletion ? "completed GPU command in this epoch; not physical display" : "unknown; no GPU completion in this epoch; numeric zeros are reset counters, not measurements"
        row["gpuDurationSeconds"] = gpu; row["submittedMonotonic"] = submitted; row["completedMonotonic"] = displayTime
        row["nalCounts"] = Dictionary(uniqueKeysWithValues: nalCounts.map { (String($0.key), $0.value) })
        row["oldEpochRejected"] = recovery.oldEpochRejected; row["currentInputConfirmed"] = recovery.confirmed
        if snapshot.signal != false, let levels = audio.levels(now: now) {
            row["audioPeakDBFS"] = levels.channels
            row["audioMeterReceivedMonotonic"] = levels.received
        }
        if let last {
            row["frameEpoch"] = last.token.epoch; row["frameRevision"] = last.token.revision
            row["frameID"] = last.id; row["rawPTS"] = String(last.stamp.rawPTS); row["timeStampFlip"] = last.stamp.flipped
            row["receivedMonotonic"] = last.stamp.received; row["decodedMonotonic"] = last.completed; row["enqueuedMonotonic"] = displayTime; row["ptsUnit"] = "unknown"
        }
        row["latestDecodedFrameID"] = frameID
        row["decodeHz"] = decodeRate
        row["displayHz"] = displayRate
        row["availableMemoryBytes"] = os_proc_available_memory()
        row["thermalState"] = ProcessInfo.processInfo.thermalState.rawValue
        row["appBuild"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        row["systemVersion"] = ProcessInfo.processInfo.operatingSystemVersionString
        log?.write("stats", row)
        let status = connection
        let actual = recovery.confirmed ? "\(input["width"] ?? "未知")×\(input["height"] ?? "未知") · \(input["showFPS"] ?? "未知")fps" : ""
        let actualCodec = recovery.confirmed && (input["codecRaw"] as? Int32) == 96 ? "H.264" : ""
        func inputValue(_ key: String) -> String? {
            input[key].map { String(describing: $0) }
        }
        let inputSource = input.isEmpty ? "未知；等待 SDK 参数" : recovery.confirmed ? "SDK / 新 SPS 核对输入" : "上次 SDK 参数；当前输入未知，待新 SPS 核对"
        let width = inputValue("width")
        let height = inputValue("height")
        let currentFormatKnown = recovery.confirmed && snapshot.signal != false
        let readout = MonitorConnectionReadout(
            resolution: currentFormatKnown ? width.flatMap { width in height.map { "\(width)×\($0)" } } : nil,
            frameRate: currentFormatKnown ? inputValue("showFPS") : nil,
            decodeRate: currentFormatKnown && decodedCount > 0 ? decodeRate.map { String(format: "%.1f", $0) } : nil,
            displayRate: currentFormatKnown && hasGPUCompletion ? displayRate.map { String(format: "%.1f", $0) } : nil,
            codec: currentFormatKnown && !actualCodec.isEmpty ? actualCodec : nil,
            signalSource: signalSource,
            signalValid: snapshot.signal,
            diagnostics: [
                .init(label: "输入规格来源", value: inputSource),
                .init(label: "width", value: width ?? "未知"),
                .init(label: "height", value: height ?? "未知"),
                .init(label: "showFPS", value: inputValue("showFPS") ?? "未知"),
                .init(label: "codecRaw", value: inputValue("codecRaw") ?? "未知"),
                .init(label: "decimal", value: inputValue("decimal") ?? "未知"),
                .init(label: "原始位深 / 色彩 / PTS 单位", value: "未知"),
                .init(label: "接收回调率（每秒）", value: receiveRate.map { String(format: "%.1f", $0) } ?? "等待统计"),
                .init(label: "解码率（每秒）", value: decodeRate.map { String(format: "%.1f", $0) } ?? "等待统计"),
                .init(label: "唯一源帧 GPU 完成率（每秒）", value: displayRate.map { String(format: "%.1f", $0) } ?? "等待统计"),
                .init(label: "队列高水位", value: "\(snapshot.packets) 个 / \(snapshot.bytes) bytes"),
                .init(label: "拒收", value: "\(snapshot.rejected)"),
                .init(label: "信号有效性", value: snapshot.signal.map { $0 ? "true" : "false" } ?? "unknown"),
                .init(label: "信号来源", value: signalSource),
                .init(label: "处理链路", value: pipeline)
            ]
        )
        let count = decodedCount
        let warning = log?.warning ?? "诊断日志不可用。"
        DispatchQueue.main.async { [weak self] in
            guard let self, self.admission.isActive(value) else { return }
            let sameRevision = self.admission.snapshot().revision == snapshot.revision
            self.status = status; self.live = isLive && sameRevision && self.monitorParameters.version == parameterVersion && self.monitorVisible; self.decoded = count
            self.actualSpec = actual
            self.actualCodec = actualCodec
            if sameRevision { self.connectionReadout = readout }
            let thermal: String
            switch ProcessInfo.processInfo.thermalState { case .nominal: thermal = "正常"; case .fair: thermal = "轻度"; case .serious: thermal = "严重"; case .critical: thermal = "紧急"; @unknown default: thermal = "未知" }
            self.rendererMetrics = hasGPUCompletion ? String(format: "GPU完成 %.1fms · 接收到提交 %.1fms · 替换 %llu · 容量高水位 %d/2 · 可用内存 %.0fMiB · 系统热状态 %@（非摄氏温度）%@", gpu*1000, max(0, submitted-(last?.stamp.received ?? submitted))*1000, replacements, renderCapacity, Double(os_proc_available_memory())/1048576, thermal, gpu > 1/30 ? " · GPU压力偏高，请关闭非关键辅助" : "") : "等待本会话首个GPU完成"
            if self.monitorParameters.values.hasActiveScopes {
                let parameters = self.monitorParameters.values
                let signal = parameters.preset.isNLog ? "normalized N-Log BT.2020 RGB/Y-prime"
                    : parameters.preset == .rec601 ? "normalized SDR RGB/Y-prime, 601 YCbCr decode matrix"
                    : "normalized SDR Rec.709 RGB/Y-prime"
                var scopes: [String: Any] = ["state": self.statisticsState, "metrics": self.statisticsMetrics, "rendererMetrics": self.rendererMetrics,
                    "source": "HDMI image from SDK; \(signal); whole clean aperture; before preview and display LUT",
                    "inputPreset": parameters.preset.rawValue,
                    "nLogCodeRange": parameters.nLogCodeRange.rawValue,
                    "decodedPixelFormat": self.monitorColor?.pixelFormat ?? "unknown",
                    "decodedRange": self.monitorColor?.range ?? "unknown",
                    "thermalState": thermal]
                if let sample = self.statisticsSnapshot {
                    scopes["frameID"] = sample.frameID; scopes["frameEpoch"] = sample.epoch; scopes["frameRevision"] = sample.revision
                    scopes["parameterVersion"] = sample.parameters; scopes["receivedMonotonic"] = sample.received
                    scopes["sampledMonotonic"] = sample.sampled; scopes["publishedMonotonic"] = sample.published
                    scopes["actualHz"] = sample.actualHz > 0 ? sample.actualHz as Any : "unknown; first sample"
                    scopes["sampleWidth"] = sample.statistics.width; scopes["sampleHeight"] = sample.statistics.height; scopes["sampleCount"] = sample.statistics.count
                    scopes["fresh"] = MonitorStatistics.fresh(received: sample.received, sampled: sample.sampled, now: ProcessInfo.processInfo.systemUptime)
                } else { scopes["fresh"] = false }
                self.event(value) { [weak self] in self?.log?.write("monitor-statistics", scopes) }
            }
            self.warning = warning
        }
    }
    func refresh() {
        if let snapshot = statisticsSnapshot, !running || monitorParameters.version != snapshot.parameters || admission.snapshot().epoch != snapshot.epoch || admission.snapshot().revision != snapshot.revision || !MonitorStatistics.fresh(received: snapshot.received, sampled: snapshot.sampled, now: ProcessInfo.processInfo.systemUptime) {
            clearStatistics(); statisticsState = "陈旧 · 超过1秒无新有效统计"
        }
        guard live else { return }
        frameLock.lock(); let frame = lastEnqueued, time = lastDisplayTime, version = lastParameterVersion; frameLock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        if !running || monitorParameters.version != version || frame.map({ !admission.acceptsForDisplay($0.token) || !MonitorFreshness.source(received: $0.stamp.received, now: now) }) != false || now - time >= 2 {
            live = false
        }
    }

    func stop(reason: String, resumeMonitoring: Bool = false) {
        dispatchPrecondition(condition: .onQueue(.main))
        if !resumeMonitoring {
            monitoringRequested = false
        }
        guard running else { return }
        admission.stop(); clearMonitor(); running = false; live = false; busy = true; status = "已停止；正在释放 SDK"
        accessoryConnected = false; actualSpec = ""; actualCodec = ""
        connectionReadout = MonitorConnectionReadout()
        audio.close()
        let module = bc, stoppedEpoch = epoch
        control.async { [weak self] in
            guard let self else { return }
            if let station = self.connectedStation { _ = module?.disconnRtmsStation(station); self.connectedStation = nil }
            if self.rtmsStarted { module?.stopRtms(); self.rtmsStarted = false }
            module?.stop()
            if let state = self.stateListener { module?.remove(state) }
            self.stateListener = nil; self.listener = nil
            self.hardwareJoined = false; self.missingStationChecks = 0
            self.work.async { [weak self] in
                guard let self else { return }
                self.timer?.cancel(); self.timer = nil; self.resetPipeline()
                self.log?.finish(reason: reason)
                let finalWarning = self.log?.warning ?? ""
                DispatchQueue.main.async {
                    guard self.epoch == stoppedEpoch, !self.running else { return }
                    self.busy = false; self.status = "已停止"
                    if !finalWarning.isEmpty { self.warning = finalWarning }
                    self.startIfRequested()
                }
            }
        }
    }
}
