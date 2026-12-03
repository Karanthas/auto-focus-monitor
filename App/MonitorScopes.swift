import SwiftUI

private let scopeTextColor = MonitorUI.foreground
private let scopeSecondaryColor = MonitorUI.secondary
private let scopeAccentColor = MonitorUI.accent
private let scopeWarningColor = MonitorUI.warning

private enum ScopePanelSize: String, CaseIterable {
    case small = "小", medium = "中", large = "大"

    var size: CGSize {
        switch self {
        case .small: return CGSize(width: 176, height: 88)
        case .medium: return CGSize(width: 192, height: 106)
        case .large: return CGSize(width: 208, height: 116)
        }
    }
}

struct MonitorScopeOverlay: View {
    @ObservedObject var session: MonitorSession
    let size: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    let singlePanel: Bool

    init(session: MonitorSession, size: CGSize, topInset: CGFloat, bottomInset: CGFloat, singlePanel: Bool = false) {
        self.session = session
        self.size = size
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.singlePanel = singlePanel
    }

    @AppStorage("monitor.scope.histogram.x") private var histogramX = -1.0
    @AppStorage("monitor.scope.histogram.y") private var histogramY = -1.0
    @AppStorage("monitor.scope.waveform.x") private var waveformX = -1.0
    @AppStorage("monitor.scope.waveform.y") private var waveformY = -1.0
    @AppStorage("monitor.scope.vectorscope.x") private var vectorscopeX = -1.0
    @AppStorage("monitor.scope.vectorscope.y") private var vectorscopeY = -1.0
    @AppStorage("monitor.scope.histogram.folded") private var histogramFolded = false
    @AppStorage("monitor.scope.waveform.folded") private var waveformFolded = false
    @AppStorage("monitor.scope.vectorscope.folded") private var vectorscopeFolded = false
    @AppStorage("monitor.scope.histogram.size") private var histogramSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.waveform.size") private var waveformSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.vectorscope.size") private var vectorscopeSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.histogram.opacity") private var histogramOpacity = 0.5
    @AppStorage("monitor.scope.waveform.opacity") private var waveformOpacity = 0.5
    @AppStorage("monitor.scope.vectorscope.opacity") private var vectorscopeOpacity = 0.5
    @AppStorage("monitor.scope.docked.focus") private var focusedScope = "waveform"
    @State private var histogramDrag = CGSize.zero
    @State private var waveformDrag = CGSize.zero
    @State private var vectorscopeDrag = CGSize.zero

    private var selection: ScopeSelection { ScopeSelection(session.monitorParameters.values, preferred: focusedScope) }
    private var usableHeight: CGFloat { max(0, size.height - topInset - bottomInset - MonitorUI.inset * 2) }
    private var usesSinglePanel: Bool {
        let stacked = selection.stacked
        return singlePanel || (stacked.count > 1 && stacked.reduce(0) { $0 + preferredHeight($1) } + MonitorUI.spacing > usableHeight)
    }
    private var visibleKinds: [ScopeKind] {
        usesSinglePanel ? selection.focused.map { [$0] } ?? [] : selection.stacked
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(visibleKinds, id: \.self) { kind in scopePanel(kind: kind) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(name: "monitor-scopes")
    }

    private func scopePanel(kind: ScopeKind) -> some View {
        let storedSize = ScopePanelSize(rawValue: sizeValue(kind)) ?? .medium
        let folded = isFolded(kind)
        let panelSize = CGSize(width: min(storedSize.size.width, max(44, size.width - MonitorUI.inset * 2)),
                               height: min(folded ? 44 : storedSize.size.height, max(44, usableHeight)))
        let origin = panelOrigin(kind: kind, panelSize: panelSize)
        let drag = dragValue(kind)
        let opacity = opacityValue(kind)
        let choices = selection.choices(for: kind, sharesWithVectorscope: !usesSinglePanel && visibleKinds.count > 1)

        let gesture = DragGesture(minimumDistance: 4, coordinateSpace: .named("monitor-scopes"))
                    .onChanged { setDrag(kind: kind, value: $0.translation, origin: origin, panelSize: panelSize) }
                    .onEnded { finishDrag(kind: kind, origin: origin, panelSize: panelSize, translation: $0.translation) }
        return ScopeCard(session: session, kind: kind, opacity: opacity, folded: folded, compact: false,
                         toggleFold: { setFolded(kind: kind, folded: !folded) }) {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal").font(.system(size: 8)).foregroundColor(scopeSecondaryColor)
                    .accessibilityHidden(true)
                    .frame(width: 18, height: folded ? 44 : 20)
                    .contentShape(Rectangle()).gesture(gesture)
                ScopePicker(kind: kind, choices: choices) { next in
                    setFolded(kind: next, folded: false)
                    focusedScope = next.rawValue
                }
                Color.clear.frame(height: folded ? 44 : 20)
                    .contentShape(Rectangle()).gesture(gesture)
            }
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .position(x: origin.x + drag.width + panelSize.width / 2,
                  y: origin.y + drag.height + panelSize.height / 2)
    }

    private func panelOrigin(kind: ScopeKind, panelSize: CGSize) -> CGPoint {
        let horizontalMargin = min(MonitorUI.inset, max(0, (size.width - panelSize.width) / 2))
        let defaultX = size.width - panelSize.width - horizontalMargin
        let preceding = visibleKinds.prefix { $0 != kind }
        let stackOffset = preceding.reduce(0) { $0 + preferredHeight($1) + MonitorUI.spacing }
        let verticalMargin = min(MonitorUI.inset, max(0, (size.height - topInset - bottomInset - panelSize.height) / 2))
        let defaultY = topInset + verticalMargin + stackOffset
        let (x, y) = position(kind)
        return clamped(CGPoint(x: x < 0 ? defaultX : x, y: y < 0 ? defaultY : y), panelSize: panelSize)
    }

    private func clamped(_ point: CGPoint, panelSize: CGSize) -> CGPoint {
        let horizontalMargin = min(MonitorUI.inset, max(0, (size.width - panelSize.width) / 2))
        let verticalMargin = min(MonitorUI.inset, max(0, (size.height - topInset - bottomInset - panelSize.height) / 2))
        let top = topInset + verticalMargin
        return CGPoint(x: min(max(horizontalMargin, point.x), max(horizontalMargin, size.width - panelSize.width - horizontalMargin)),
                       y: min(max(top, point.y), max(top, size.height - bottomInset - panelSize.height - verticalMargin)))
    }

    private func preferredHeight(_ kind: ScopeKind) -> CGFloat {
        isFolded(kind) ? 44 : (ScopePanelSize(rawValue: sizeValue(kind)) ?? .medium).size.height
    }

    private func setFolded(kind: ScopeKind, folded: Bool) {
        switch kind { case .histogram: histogramFolded = folded; case .waveform: waveformFolded = folded; case .vectorscope: vectorscopeFolded = folded }
    }

    private func setDrag(kind: ScopeKind, value: CGSize, origin: CGPoint, panelSize: CGSize) {
        let destination = clamped(CGPoint(x: origin.x + value.width, y: origin.y + value.height), panelSize: panelSize)
        let bounded = CGSize(width: destination.x - origin.x, height: destination.y - origin.y)
        switch kind { case .histogram: histogramDrag = bounded; case .waveform: waveformDrag = bounded; case .vectorscope: vectorscopeDrag = bounded }
    }

    private func finishDrag(kind: ScopeKind, origin: CGPoint, panelSize: CGSize, translation: CGSize) {
        let destination = clamped(CGPoint(x: origin.x + translation.width, y: origin.y + translation.height), panelSize: panelSize)
        switch kind {
        case .histogram: histogramX = destination.x; histogramY = destination.y; histogramDrag = .zero
        case .waveform: waveformX = destination.x; waveformY = destination.y; waveformDrag = .zero
        case .vectorscope: vectorscopeX = destination.x; vectorscopeY = destination.y; vectorscopeDrag = .zero
        }
    }

    private func isFolded(_ kind: ScopeKind) -> Bool {
        switch kind { case .histogram: return histogramFolded; case .waveform: return waveformFolded; case .vectorscope: return vectorscopeFolded }
    }
    private func sizeValue(_ kind: ScopeKind) -> String {
        switch kind { case .histogram: return histogramSize; case .waveform: return waveformSize; case .vectorscope: return vectorscopeSize }
    }
    private func opacityValue(_ kind: ScopeKind) -> Double {
        switch kind { case .histogram: return histogramOpacity; case .waveform: return waveformOpacity; case .vectorscope: return vectorscopeOpacity }
    }
    private func dragValue(_ kind: ScopeKind) -> CGSize {
        switch kind { case .histogram: return histogramDrag; case .waveform: return waveformDrag; case .vectorscope: return vectorscopeDrag }
    }
    private func position(_ kind: ScopeKind) -> (Double, Double) {
        switch kind { case .histogram: return (histogramX, histogramY); case .waveform: return (waveformX, waveformY); case .vectorscope: return (vectorscopeX, vectorscopeY) }
    }
}

struct MonitorDockedScopes: View {
    @ObservedObject var session: MonitorSession
    let size: CGSize
    let singlePanel: Bool

    init(session: MonitorSession, size: CGSize, singlePanel: Bool = false) {
        self.session = session
        self.size = size
        self.singlePanel = singlePanel
    }

    @AppStorage("monitor.scope.docked.focus") private var focusedScope = "waveform"
    @AppStorage("monitor.scope.histogram.folded") private var histogramFolded = false
    @AppStorage("monitor.scope.waveform.folded") private var waveformFolded = false
    @AppStorage("monitor.scope.vectorscope.folded") private var vectorscopeFolded = false
    @AppStorage("monitor.scope.histogram.opacity") private var histogramOpacity = 0.5
    @AppStorage("monitor.scope.waveform.opacity") private var waveformOpacity = 0.5
    @AppStorage("monitor.scope.vectorscope.opacity") private var vectorscopeOpacity = 0.5

    private var selection: ScopeSelection { ScopeSelection(session.monitorParameters.values, preferred: focusedScope) }
    private let stackSpacing: CGFloat = 7
    private var expandedCount: Int { selection.stacked.filter { !isFolded($0) }.count }
    private var stackChromeHeight: CGFloat {
        CGFloat(selection.stacked.count - expandedCount) * 44 + stackSpacing
    }
    private var canStack: Bool {
        !singlePanel && selection.stacked.count > 1 && size.width >= 132
            && size.height >= stackChromeHeight + CGFloat(expandedCount) * 84
    }

    private var occupiedHeight: CGFloat {
        if canStack, expandedCount == 0 { return stackChromeHeight }
        if !canStack, let focused = selection.focused, isFolded(focused) { return 44 }
        return size.height
    }

    var body: some View {
        Group {
            if canStack {
                let panelHeight = (size.height - stackChromeHeight) / CGFloat(max(1, expandedCount))
                VStack(spacing: stackSpacing) {
                    ForEach(selection.stacked, id: \.self) { kind in
                        dockedCard(kind, height: panelHeight)
                    }
                }
            } else if let focused = selection.focused {
                dockedCard(focused, height: size.height)
            }
        }
        .frame(width: max(0, size.width), height: max(0, occupiedHeight), alignment: .top)
    }

    private func isFolded(_ kind: ScopeKind) -> Bool {
        switch kind { case .waveform: return waveformFolded; case .histogram: return histogramFolded; case .vectorscope: return vectorscopeFolded }
    }

    private func toggleFold(_ kind: ScopeKind) {
        switch kind { case .waveform: waveformFolded.toggle(); case .histogram: histogramFolded.toggle(); case .vectorscope: vectorscopeFolded.toggle() }
    }

    private func scopeOpacity(_ kind: ScopeKind) -> Double {
        switch kind { case .waveform: return waveformOpacity; case .histogram: return histogramOpacity; case .vectorscope: return vectorscopeOpacity }
    }

    private func dockedCard(_ kind: ScopeKind, height: CGFloat) -> some View {
        let folded = isFolded(kind)
        return ScopeCard(session: session, kind: kind, opacity: scopeOpacity(kind), folded: folded, compact: true,
                         toggleFold: { toggleFold(kind) }) {
            ScopePicker(kind: kind, choices: selection.choices(for: kind, sharesWithVectorscope: canStack)) { next in
                if isFolded(next) { toggleFold(next) }
                focusedScope = next.rawValue
            }
        }
        .frame(width: size.width, height: folded ? 44 : height)
    }
}

private enum ScopeKind: String {
    case waveform, histogram, vectorscope

    var title: String { rawValue.uppercased() }
    var heading: some View {
        Text(title).font(.system(size: 11, weight: .semibold)).fixedSize()
            .accessibilityAddTraits(.isHeader)
    }
}

private struct ScopeSelection {
    let enabled: [ScopeKind]
    let preferred: String

    init(_ parameters: MonitorParameters.Values, preferred: String) {
        var enabled: [ScopeKind] = []
        if parameters.waveformEnabled { enabled.append(.waveform) }
        if parameters.histogramEnabled { enabled.append(.histogram) }
        if parameters.vectorscopeEnabled { enabled.append(.vectorscope) }
        self.enabled = enabled
        self.preferred = preferred
    }

    private var charts: [ScopeKind] { enabled.filter { $0 != .vectorscope } }
    var focused: ScopeKind? { enabled.first { $0.rawValue == preferred } ?? enabled.first }
    var stacked: [ScopeKind] {
        // Waveform and histogram share one slot even when the vectorscope has its own card.
        let chart = focused == .histogram ? ScopeKind.histogram : charts.first
        return enabled.filter { $0 == chart || $0 == .vectorscope }
    }

    func choices(for kind: ScopeKind, sharesWithVectorscope: Bool) -> [ScopeKind] {
        if !sharesWithVectorscope { return enabled }
        return kind == .vectorscope ? [] : charts
    }
}

private struct ScopePicker: View {
    let kind: ScopeKind
    let choices: [ScopeKind]
    let select: (ScopeKind) -> Void

    var body: some View {
        if choices.count > 1 {
            Menu {
                Picker("显示的示波器", selection: Binding(get: { kind }, set: select)) {
                    ForEach(choices, id: \.self) { Text($0.title).tag($0) }
                }
            } label: {
                HStack(spacing: 4) {
                    kind.heading
                    Image(systemName: "chevron.down").font(.system(size: 7, weight: .semibold))
                        .foregroundColor(scopeSecondaryColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel("切换示波器").accessibilityValue(kind.title)
        } else {
            kind.heading
        }
    }
}

struct MonitorScopeSettings: View {
    @ObservedObject var session: MonitorSession
    @AppStorage("monitor.scope.histogram.x") private var histogramX = -1.0
    @AppStorage("monitor.scope.histogram.y") private var histogramY = -1.0
    @AppStorage("monitor.scope.waveform.x") private var waveformX = -1.0
    @AppStorage("monitor.scope.waveform.y") private var waveformY = -1.0
    @AppStorage("monitor.scope.vectorscope.x") private var vectorscopeX = -1.0
    @AppStorage("monitor.scope.vectorscope.y") private var vectorscopeY = -1.0
    @AppStorage("monitor.scope.histogram.size") private var histogramSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.waveform.size") private var waveformSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.vectorscope.size") private var vectorscopeSize = ScopePanelSize.medium.rawValue
    @AppStorage("monitor.scope.histogram.opacity") private var histogramOpacity = 0.5
    @AppStorage("monitor.scope.waveform.opacity") private var waveformOpacity = 0.5
    @AppStorage("monitor.scope.vectorscope.opacity") private var vectorscopeOpacity = 0.5
    @AppStorage("monitor.scope.waveform.mode") private var waveformModeValue = MonitorWaveformMode.luma.rawValue
    @AppStorage("monitor.scope.docked.focus") private var focusedScope = "waveform"

    private var parameters: MonitorParameters.Values { session.monitorParameters.values }

    var body: some View {
        VStack(alignment: .leading, spacing: MonitorUI.spacing) {
            MonitorCard(title: "直方图", status: parameters.histogramEnabled ? "已开启" : "已关闭", compact: true) {
                VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                    Toggle("启用直方图", isOn: monitorBinding(\.histogramEnabled))
                        .tint(scopeAccentColor)
                        .frame(minHeight: 44)
                    settingLabel("类型")
                    MonitorSegments(selection: monitorBinding(\.histogramMode),
                                    options: MonitorHistogramMode.allCases) { $0.rawValue }
                    presentationSettings(size: $histogramSize, opacity: $histogramOpacity)
                }
            }

            MonitorCard(title: "波形图", status: parameters.waveformEnabled ? "已开启" : "已关闭", compact: true) {
                VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                    Toggle("启用波形图", isOn: monitorBinding(\.waveformEnabled))
                        .tint(scopeAccentColor)
                        .frame(minHeight: 44)
                    settingLabel("类型")
                    MonitorSegments(selection: $waveformModeValue,
                                    options: MonitorWaveformMode.allCases.map(\.rawValue)) { $0 }
                    presentationSettings(size: $waveformSize, opacity: $waveformOpacity)
                }
            }

            MonitorCard(title: "矢量示波器", status: parameters.vectorscopeEnabled ? "已开启" : "已关闭", compact: true) {
                VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                    Toggle("显示矢量示波器", isOn: monitorBinding(\.vectorscopeEnabled))
                        .tint(scopeAccentColor)
                        .frame(minHeight: 44)
                    presentationSettings(size: $vectorscopeSize, opacity: $vectorscopeOpacity)
                }
            }

            MonitorCard(title: "显示与位置", compact: true) {
                VStack(alignment: .leading, spacing: MonitorUI.spacing) {
                    settingLabel("优先显示")
                    MonitorSegments(selection: $focusedScope,
                                    options: [ScopeKind.waveform.rawValue,
                                              ScopeKind.histogram.rawValue,
                                              ScopeKind.vectorscope.rawValue]) { focusedLabel($0) }

                    Button("还原示波器位置") {
                        histogramX = -1; histogramY = -1; waveformX = -1; waveformY = -1; vectorscopeX = -1; vectorscopeY = -1
                    }
                    .buttonStyle(MonitorActionStyle(.secondary, fillsWidth: true))
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("统计")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(scopeTextColor)
                Text("全源帧 · 等距降采样 · 显示 LUT 前")
                    .font(.caption)
                    .foregroundColor(scopeSecondaryColor)
            }
            .padding(.horizontal, MonitorUI.inset)
        }
    }

    private func monitorBinding<T>(_ keyPath: WritableKeyPath<MonitorParameters.Values, T>) -> Binding<T> {
        Binding(get: { parameters[keyPath: keyPath] }, set: { value in session.changeMonitor { $0[keyPath: keyPath] = value } })
    }

    @ViewBuilder private func presentationSettings(size: Binding<String>, opacity: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            settingLabel("尺寸")
            MonitorSegments(selection: size, options: ScopePanelSize.allCases.map(\.rawValue)) { $0 }
        }
        VStack(alignment: .leading, spacing: 6) {
            settingLabel("透明度")
            MonitorSegments(selection: opacity, options: [0.35, 0.5, 0.65, 0.8]) { "\(Int($0 * 100))%" }
        }
    }

    private func settingLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundColor(scopeSecondaryColor)
    }

    private func focusedLabel(_ value: String) -> String {
        switch value {
        case ScopeKind.histogram.rawValue: return "直方图"
        case ScopeKind.vectorscope.rawValue: return "矢量"
        default: return "波形"
        }
    }
}

private struct ScopeCard<Title: View>: View {
    @ObservedObject var session: MonitorSession
    let kind: ScopeKind
    let opacity: Double
    let folded: Bool
    let compact: Bool
    let toggleFold: () -> Void
    @ViewBuilder let title: () -> Title
    @AppStorage("monitor.scope.waveform.mode") private var waveformModeValue = MonitorWaveformMode.luma.rawValue

    private var parameters: MonitorParameters.Values { session.monitorParameters.values }
    private var snapshot: MonitorStatisticsSnapshot? { session.statisticsSnapshot }
    private var state: String { session.statisticsState }
    private var waveformMode: MonitorWaveformMode { MonitorWaveformMode(rawValue: waveformModeValue) ?? .luma }
    private var histogramMode: Binding<MonitorHistogramMode> {
        Binding(get: { parameters.histogramMode }, set: { mode in session.changeMonitor { $0.histogramMode = mode } })
    }

    var body: some View {
        let status = scopeShortStatus(snapshot: snapshot, state: state)
        let showsStatus = !folded && kind != .vectorscope && snapshot != nil && status != "正常"
        VStack(spacing: 0) {
            HStack(alignment: folded ? .center : .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    title()
                    if !folded { modeLabel }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8).padding(.top, folded ? 0 : 4)

                Button(action: toggleFold) {
                    VStack(spacing: 2) {
                        HStack(spacing: 4) {
                            if folded {
                                Circle().fill(scopeStatusColor(snapshot: snapshot, state: state)).frame(width: 5, height: 5)
                            }
                            Image(systemName: folded ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .semibold))
                        }
                        if showsStatus {
                            Text(status).font(.system(size: 9)).foregroundColor(scopeWarningColor).fixedSize()
                        }
                    }
                    .foregroundColor(scopeSecondaryColor)
                    .frame(width: 38, height: folded ? 44 : 33)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(folded ? "展开\(kind.title)" : "折叠\(kind.title)")
                .accessibilityValue(folded || showsStatus ? status : "")
            }

            if !folded {
                plot.padding(.horizontal, 5).padding(.bottom, 5)
            }
        }
        .foregroundColor(scopeTextColor)
        .monitorCardSurface(opacity: opacity)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var modeLabel: some View {
        switch kind {
        case .waveform:
            Menu {
                Picker("波形模式", selection: $waveformModeValue) {
                    ForEach(MonitorWaveformMode.allCases, id: \.rawValue) { mode in
                        Text(waveformLabel(mode)).tag(mode.rawValue)
                    }
                }
            } label: { modeBadge(waveformLabel(waveformMode)) }
            .buttonStyle(.plain).accessibilityLabel("波形模式").accessibilityValue(waveformLabel(waveformMode))
        case .histogram:
            Menu {
                Picker("直方图模式", selection: histogramMode) {
                    ForEach(MonitorHistogramMode.allCases, id: \.self) { mode in
                        Text(histogramLabel(mode)).tag(mode)
                    }
                }
            } label: { modeBadge(histogramLabel(parameters.histogramMode)) }
            .buttonStyle(.plain).accessibilityLabel("直方图模式").accessibilityValue(histogramLabel(parameters.histogramMode))
        case .vectorscope:
            Text("Cb / Cr").font(.system(size: 9, weight: .medium)).foregroundColor(scopeSecondaryColor)
        }
    }

    private func modeBadge(_ label: String) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.system(size: 9, weight: .semibold)).fixedSize()
            Image(systemName: "chevron.down").font(.system(size: 6, weight: .semibold))
        }
        .foregroundColor(scopeAccentColor)
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(scopeAccentColor.opacity(0.13), in: Capsule())
    }

    private func waveformLabel(_ mode: MonitorWaveformMode) -> String {
        switch mode {
        case .luma: return "LUMA"
        case .rgbOverlay: return "RGB"
        case .rgbParade: return "RGB PARADE"
        }
    }

    private func histogramLabel(_ mode: MonitorHistogramMode) -> String { mode == .rgb ? "RGB" : "LUMA" }

    @ViewBuilder private var plot: some View {
        if kind == .vectorscope {
            VectorscopePlot(snapshot: snapshot, state: state, coefficients: parameters.preset.lumaCoefficients, compact: compact)
        } else {
            ScopePlot(snapshot: snapshot, state: state, waveform: kind == .waveform,
                      waveformMode: waveformMode, mode: parameters.histogramMode, compact: compact)
        }
    }
}

private let scopePlotBackground = Color(white: 0.045)
private let scopeChannelColors = [
    Color(red: 1, green: 0.26, blue: 0.28),
    Color(red: 0.24, green: 0.94, blue: 0.40),
    Color(red: 0.33, green: 0.63, blue: 1)
]

private struct VectorscopePlot: View {
    let snapshot: MonitorStatisticsSnapshot?
    let state: String
    let coefficients: [Double]
    let compact: Bool

    var body: some View {
        Group {
            if let snapshot, snapshot.statistics.chroma.contains(where: { $0 > 0 }) {
                VStack(spacing: 2) {
                    ZStack {
                        Canvas { context, size in draw(snapshot.statistics.chroma, in: &context, size: size) }
                            .allowsHitTesting(false).accessibilityHidden(true)
                        Text("Cr").font(.system(size: 8, design: .monospaced)).foregroundColor(scopeSecondaryColor)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Text("Cb").font(.system(size: 8, design: .monospaced)).foregroundColor(scopeSecondaryColor)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        if scopeShortStatus(snapshot: snapshot, state: state) != "正常" {
                            Text(scopeShortStatus(snapshot: snapshot, state: state)).font(.system(size: 8)).foregroundColor(scopeWarningColor)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        }
                    }
                    .padding(3)
                    .background(scopePlotBackground)
                    if !compact {
                        Text("点=实测 · 彩环=75%目标 · LUT前").font(.system(size: 8)).foregroundColor(scopeSecondaryColor)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("矢量示波器，中心为零色度，横轴 Cb，纵轴 Cr；亮点为 LUT 前真实采样，彩色环为按当前亮度系数计算的百分之七十五标准色参考目标，不是实测数据")
            } else {
                Text(snapshot == nil ? state : "等待色度统计").font(.caption2).foregroundColor(scopeWarningColor)
                    .lineLimit(2).minimumScaleFactor(0.8).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func draw(_ chroma: [UInt32], in context: inout GraphicsContext, size: CGSize) {
        guard chroma.count == 128*128 else { return }
        let side = min(size.width, size.height), origin = CGPoint(x: (size.width-side)/2, y: (size.height-side)/2)
        let center = CGPoint(x: origin.x+side/2, y: origin.y+side/2)
        context.stroke(Path(ellipseIn: CGRect(x: origin.x, y: origin.y, width: side, height: side)), with: .color(scopeSecondaryColor.opacity(0.22)), lineWidth: 0.5)
        var axes = Path()
        axes.move(to: CGPoint(x: origin.x, y: center.y)); axes.addLine(to: CGPoint(x: origin.x+side, y: center.y))
        axes.move(to: CGPoint(x: center.x, y: origin.y)); axes.addLine(to: CGPoint(x: center.x, y: origin.y+side))
        context.stroke(axes, with: .color(scopeSecondaryColor.opacity(0.4)), lineWidth: 0.6)
        let maximum = max(1, chroma.max() ?? 1)
        var paths = [Path](repeating: Path(), count: 4)
        for index in chroma.indices where chroma[index] > 0 {
            let level = min(3, Int(sqrt(Double(chroma[index])/Double(maximum))*3)), point = point(index: index, origin: origin, side: side)
            paths[level].addRect(CGRect(x: point.x, y: point.y, width: max(1, side/128), height: max(1, side/128)))
        }
        for level in 0..<4 { context.fill(paths[level], with: .color(scopeAccentColor.opacity(0.22+Double(level)*0.22))) }
        for target in targets {
            let index = MonitorStatistics.chromaIndex(red: target.rgb[0], green: target.rgb[1], blue: target.rgb[2], coefficients: coefficients)
            let point = point(index: index, origin: origin, side: side)
            context.stroke(Path(ellipseIn: CGRect(x: point.x-3, y: point.y-3, width: 6, height: 6)), with: .color(target.color.opacity(0.9)), lineWidth: 1)
            context.draw(Text(target.label).font(.system(size: 6, weight: .medium)).foregroundColor(target.color),
                         at: CGPoint(x: point.x+4, y: point.y-4), anchor: .bottomLeading)
        }
    }

    private func point(index: Int, origin: CGPoint, side: CGFloat) -> CGPoint {
        CGPoint(x: origin.x+(Double(index%128)+0.5)*side/128,
                y: origin.y+(127.5-Double(index/128))*side/128)
    }

    private var targets: [(label: String, rgb: [Double], color: Color)] {
        [("R", [0.75,0,0], .red), ("Y", [0.75,0.75,0], .yellow), ("G", [0,0.75,0], .green),
         ("C", [0,0.75,0.75], .cyan), ("B", [0,0,0.75], .blue), ("M", [0.75,0,0.75], .purple)]
    }
}

private struct ScopePlot: View {
    let snapshot: MonitorStatisticsSnapshot?
    let state: String
    let waveform: Bool
    let waveformMode: MonitorWaveformMode
    let mode: MonitorHistogramMode
    let compact: Bool

    var body: some View {
        Group {
            if let snapshot {
                Canvas { context, size in
                    draw(snapshot.statistics, in: context, size: size)
                }
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityDescription)
            } else {
                Text(state).font(.caption2).foregroundColor(scopeWarningColor)
                    .lineLimit(2).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(scopePlotBackground)
    }

    private var isParade: Bool { waveform && waveformMode == .rgbParade }

    private func draw(_ statistics: MonitorStatistics, in context: GraphicsContext, size: CGSize) {
        guard size.width > 33, size.height > 22 else { return }
        let plot = CGRect(x: 27, y: 7, width: size.width - 33, height: size.height - 22)
        drawAxes(in: context, plot: plot)

        var signal = context
        signal.clip(to: Path(plot))
        if waveform {
            let isLuma = waveformMode == .luma
            let channels = isLuma ? [statistics.waveform] : statistics.rgbWaveform
            let colors = isLuma ? [Color.white] : scopeChannelColors
            let peak = max(1, channels.compactMap { $0.max() }.max() ?? 1)
            if waveformMode == .rgbOverlay { signal.blendMode = .plusLighter }
            for (index, (bins, color)) in zip(channels, colors).enumerated() {
                let region = waveformRegion(index, in: plot)
                drawWaveform(bins, color: color, peak: peak, in: signal, plot: region)
            }
        } else {
            let channels = mode == .luma ? [statistics.luma] : statistics.rgb
            let colors = mode == .luma ? [Color.white] : scopeChannelColors
            let peak = max(1, channels.compactMap { $0.max() }.max() ?? 1)
            if mode == .rgb { signal.blendMode = .plusLighter }
            for (bins, color) in zip(channels, colors) {
                drawHistogram(bins, color: color, peak: peak, in: signal, plot: plot)
            }
        }
    }

    private func waveformRegion(_ channel: Int, in plot: CGRect) -> CGRect {
        guard isParade else { return plot }
        let width = plot.width / 3
        return CGRect(x: plot.minX + CGFloat(channel) * width, y: plot.minY, width: width, height: plot.height)
    }

    private func drawWaveform(_ bins: [UInt32], color: Color, peak: UInt32, in context: GraphicsContext, plot: CGRect) {
        guard bins.count == 256 * 256 else { return }
        let columnWidth = plot.width / 256
        let binHeight = plot.height / 256
        let markWidth = min(0.76, columnWidth * 0.86)
        let markHeight = min(0.55, max(0.26, binHeight * 0.8))
        let opacities = [0.10, 0.18, 0.31, 0.48, 0.70, 0.96]
        var marks = Array(repeating: Path(), count: opacities.count)
        for index in bins.indices where bins[index] > 0 {
            let level = Int(sqrt(Double(bins[index]) / Double(peak)) * Double(opacities.count - 1))
            let x = plot.minX + (CGFloat(index % 256) + 0.5) * columnWidth
            let y = plot.maxY - (CGFloat(index / 256) + 0.5) * binHeight
            marks[level].addRect(CGRect(x: x - markWidth / 2, y: y - markHeight / 2, width: markWidth, height: markHeight))
        }
        for (path, opacity) in zip(marks, opacities) {
            context.fill(path, with: .color(color.opacity(opacity)))
        }
    }

    private func drawHistogram(_ bins: [UInt32], color: Color, peak: UInt32, in context: GraphicsContext, plot: CGRect) {
        guard bins.count == 256 else { return }
        let step = plot.width / 255
        var previous = CGPoint(x: plot.minX, y: plot.maxY - plot.height * CGFloat(bins[0]) / CGFloat(peak))
        var outline = Path()
        var area = Path()
        outline.move(to: previous)
        area.move(to: previous)
        for index in 1..<bins.count {
            let point = CGPoint(x: plot.minX + CGFloat(index) * step,
                                y: plot.maxY - plot.height * CGFloat(bins[index]) / CGFloat(peak))
            let middleX = (previous.x + point.x) / 2
            // Round the shape between bins while keeping each bin's plotted value.
            let control1 = CGPoint(x: middleX, y: previous.y)
            let control2 = CGPoint(x: middleX, y: point.y)
            area.addCurve(to: point, control1: control1, control2: control2)
            if bins[index - 1] > 0 || bins[index] > 0 {
                outline.addCurve(to: point, control1: control1, control2: control2)
            } else {
                outline.move(to: point)
            }
            previous = point
        }
        area.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        area.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
        area.closeSubpath()
        context.fill(area, with: .color(color.opacity(0.22)))
        context.stroke(outline, with: .color(color.opacity(0.83)), lineWidth: 0.8)
    }

    private func drawAxes(in context: GraphicsContext, plot: CGRect) {
        var major = Path()
        var minor = Path()
        for tick in 0...4 {
            let y = plot.minY + CGFloat(tick) * plot.height / 4
            let from = CGPoint(x: plot.minX, y: y)
            let to = CGPoint(x: plot.maxX, y: y)
            if tick.isMultiple(of: 2) {
                major.move(to: from)
                major.addLine(to: to)
                axisLabel("\(100 - tick * 25)%", at: CGPoint(x: plot.minX - 3, y: y), anchor: .trailing, in: context)
            } else {
                minor.move(to: from)
                minor.addLine(to: to)
            }
        }

        let divisions = isParade ? 12 : 4
        for tick in 0...divisions {
            let x = plot.minX + CGFloat(tick) * plot.width / CGFloat(divisions)
            if tick.isMultiple(of: 4) {
                major.move(to: CGPoint(x: x, y: plot.minY))
                major.addLine(to: CGPoint(x: x, y: plot.maxY))
            } else {
                minor.move(to: CGPoint(x: x, y: plot.minY))
                minor.addLine(to: CGPoint(x: x, y: plot.maxY))
            }
        }
        context.stroke(minor, with: .color(Color.white.opacity(0.085)), lineWidth: 0.5)
        context.stroke(major, with: .color(Color.white.opacity(0.22)), lineWidth: 0.5)

        let footerY = plot.maxY + 8
        if isParade {
            for (index, label) in ["R", "G", "B"].enumerated() {
                axisLabel(label, at: CGPoint(x: waveformRegion(index, in: plot).midX, y: footerY),
                          anchor: .center, color: scopeChannelColors[index], in: context)
            }
        } else if waveform {
            axisLabel("左", at: CGPoint(x: plot.minX, y: footerY), anchor: .leading, in: context)
            axisLabel("画面宽度", at: CGPoint(x: plot.midX, y: footerY), anchor: .center, in: context)
            axisLabel("右", at: CGPoint(x: plot.maxX, y: footerY), anchor: .trailing, in: context)
        } else {
            let showBins = plot.width >= 116
            axisLabel("峰值", at: CGPoint(x: plot.minX - 3, y: footerY), anchor: .trailing, in: context)
            axisLabel(showBins ? "0 暗部" : "暗部", at: CGPoint(x: plot.minX, y: footerY), anchor: .leading, in: context)
            axisLabel(showBins ? "128 中间调" : "中间调", at: CGPoint(x: plot.midX, y: footerY), anchor: .center, in: context)
            axisLabel(showBins ? "255 高光" : "高光", at: CGPoint(x: plot.maxX, y: footerY), anchor: .trailing, in: context)
        }
    }

    private func axisLabel(_ label: String, at position: CGPoint, anchor: UnitPoint,
                           color: Color = scopeSecondaryColor, in context: GraphicsContext) {
        context.draw(Text(label).font(.system(size: compact ? 7.5 : 8.5, design: .monospaced)).foregroundColor(color),
                     at: position, anchor: anchor)
    }

    private var accessibilityDescription: String {
        if !waveform { return "直方图，纵轴为峰值归一化百分比，横轴信号值零到二百五十五；显示 LUT 前真实采样计数" }
        switch waveformMode {
        case .luma: return "亮度波形，纵轴零至百分之一百 Y 撇，横轴画面宽度；显示 LUT 前真实采样"
        case .rgbOverlay: return "RGB 叠加波形，红绿蓝可区分叠加，共用零至百分之一百信号轴和画面横坐标；显示 LUT 前真实采样"
        case .rgbParade: return "RGB 分列波形，从左到右为红绿蓝，每列使用相同画面横坐标和零至百分之一百信号轴；显示 LUT 前真实采样"
        }
    }
}

private func scopeShortStatus(snapshot: MonitorStatisticsSnapshot?, state: String) -> String {
    if state.contains("暂停") { return "暂停" }
    if state.contains("降频") { return "降频" }
    if state.contains("陈旧") { return "陈旧" }
    if snapshot == nil { return "待输入" }
    return "正常"
}

private func scopeStatusColor(snapshot: MonitorStatisticsSnapshot?, state: String) -> Color {
    scopeShortStatus(snapshot: snapshot, state: state) == "正常" ? MonitorUI.normal : scopeWarningColor
}
