import SwiftUI

enum MonitorUI {
    static let background = Color(red: 14/255, green: 19/255, blue: 24/255)
    static let card = Color(red: 26/255, green: 34/255, blue: 42/255)
    static let foreground = Color(red: 232/255, green: 237/255, blue: 242/255)
    static let secondary = Color(red: 167/255, green: 179/255, blue: 190/255)
    static let accent = Color(red: 54/255, green: 214/255, blue: 202/255)
    static let normal = Color(red: 89/255, green: 212/255, blue: 128/255)
    static let warning = Color(red: 244/255, green: 184/255, blue: 74/255)
    static let error = Color(red: 240/255, green: 106/255, blue: 106/255)
    static let border = Color.white.opacity(0.09)
    static let radius: CGFloat = 14
    static let inset: CGFloat = 16
    static let spacing: CGFloat = 14
}

extension View {
    func monitorCardSurface(opacity: Double = 1) -> some View {
        let shape = RoundedRectangle(cornerRadius: MonitorUI.radius)
        return background(MonitorUI.card.opacity(opacity), in: shape)
            .overlay(shape.strokeBorder(MonitorUI.border).allowsHitTesting(false))
    }
}

struct MonitorSectionHeader: View {
    let title: String
    var status: String? = nil
    var compact = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: compact ? 11 : 16, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let status {
                Spacer(minLength: 4)
                Text(status).font(.caption.weight(.medium)).foregroundColor(MonitorUI.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(MonitorUI.border, in: Capsule())
            }
        }
    }
}

struct MonitorCard<Content: View>: View {
    let title: String?
    let status: String?
    let compact: Bool
    let content: Content

    init(title: String? = nil, status: String? = nil, compact: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.status = status
        self.compact = compact
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 11) {
            if let title { MonitorSectionHeader(title: title, status: status, compact: compact) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(compact ? 9 : MonitorUI.inset)
        .monitorCardSurface()
    }
}

struct MonitorMetric: View {
    let label: String
    let value: String
    var prominent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundColor(MonitorUI.secondary)
            Text(value).font(.system(size: prominent ? 22 : 14, weight: prominent ? .semibold : .medium))
                .monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }
}

struct MonitorActionStyle: ButtonStyle {
    enum Role { case primary, secondary, destructive }
    let role: Role
    let fillsWidth: Bool
    @Environment(\.isEnabled) private var enabled

    init(_ role: Role, fillsWidth: Bool = true) {
        self.role = role
        self.fillsWidth = fillsWidth
    }

    func makeBody(configuration: Configuration) -> some View {
        let primary = enabled && role == .primary
        let textColor: Color = primary ? MonitorUI.background : role == .destructive ? MonitorUI.error : MonitorUI.foreground
        return configuration.label
            .font(.system(size: 14, weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundColor(textColor)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(minWidth: 44, maxWidth: fillsWidth ? .infinity : nil, minHeight: 44)
            .background(primary ? MonitorUI.accent : MonitorUI.border, in: RoundedRectangle(cornerRadius: 10))
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.42)
    }
}

struct MonitorSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [Value]
    let label: (Value) -> String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button { selection = option } label: {
                    Text(label(option)).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundColor(selected ? MonitorUI.accent : MonitorUI.secondary)
                        .background(selected ? MonitorUI.accent.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? MonitorUI.accent.opacity(0.65) : Color.clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(.horizontal, 3)
            .background(MonitorUI.background, in: RoundedRectangle(cornerRadius: 10))
    }
}
