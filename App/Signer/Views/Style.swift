import SwiftUI
import UIKit

/// Shared surfaces for Signer. Keep system text, navigation, and controls so that they
/// still respond to appearance, size categories and accessibility preferences.
enum Ink {
    static let accent = adaptive(light: 0x3555CE, dark: 0x97B2FF)
    static let canvas = adaptive(light: 0xF2F4F9, dark: 0x0B0D13)
    static let good = adaptive(light: 0x087655, dark: 0x5CDFB6)
    static let warning = adaptive(light: 0x945100, dark: 0xFFBD69)
    static let danger = adaptive(light: 0xB6243E, dark: 0xFF8491)
    static let blue = Color(red: 0.19, green: 0.31, blue: 0.79)
    static let wash = LinearGradient(colors: [Color(red: 0.12, green: 0.20, blue: 0.53), blue,
                                             Color(red: 0.36, green: 0.27, blue: 0.78)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)

    private static func adaptive(light: Int, dark: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

extension View {
    func signerList() -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Ink.canvas.ignoresSafeArea())
    }

    /// A full-width illustration, filter, or empty state inside an inset list.
    func bareRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    func actionDock() -> some View {
        frame(maxWidth: 600)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
            .overlay(alignment: .top) { Divider() }
    }
}

/// White-on-blue stays high contrast even when the general tint becomes pale in dark mode.
struct PrimaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var inverted = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(inverted ? Ink.blue : Color.white)
            .padding(.vertical, 12).padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background {
                if inverted { Color.white } else { Ink.wash }
            }
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.48 : configuration.isPressed ? 0.72 : 1)
    }
}

/// App Store-like compact actions with a full-height tap target, even inside a List.
struct RowActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.bold())
            .foregroundStyle(Ink.accent)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .frame(minWidth: 68)
            .background(Ink.accent.opacity(configuration.isPressed ? 0.24 : 0.11), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
    }
}

struct SymbolTile: View {
    let symbol: String
    var color: Color = Ink.accent
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.47, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A consistent label for one destination. Only the title carries the headline weight.
struct ToolLabel: View {
    let symbol: String
    let title: String
    var detail: String? = nil
    var color: Color = Ink.accent

    var body: some View {
        HStack(spacing: 12) {
            SymbolTile(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
        }
        .padding(.vertical, 3)
    }
}

/// The small repeated seal echoes the segmented circle on the home-screen icon.
struct Seal: View {
    var size: CGFloat = 46

    var body: some View {
        ZStack {
            Circle().strokeBorder(style: StrokeStyle(lineWidth: size * 0.086,
                                                     dash: [size * 0.18, size * 0.059]))
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.46, weight: .bold, design: .rounded))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A stack of documents drawn at the final display size, rather than a bitmap placeholder.
struct PaperStack: View {
    let symbol: String
    var body: some View {
        ZStack {
            ForEach(1...2, id: \.self) { index in
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(.white.opacity(index == 1 ? 0.19 : 0.42))
                    .frame(width: 65, height: 76)
                    .rotationEffect(.degrees(index == 1 ? -23 : 21))
                    .offset(x: index == 1 ? -16 : 16, y: 4)
            }
            RoundedRectangle(cornerRadius: 17, style: .continuous)
                .fill(.white.gradient)
                .frame(width: 66, height: 78)
                .overlay {
                    Group {
                        if symbol == "seal" {
                            Seal(size: 43)
                        } else {
                            Image(systemName: symbol).font(.system(size: 31, weight: .semibold))
                        }
                    }.foregroundStyle(Ink.blue)
                }
                .shadow(color: Color.black.opacity(0.15), radius: 7, y: 4)
                .rotationEffect(.degrees(-5))
                .offset(y: -5)
        }
        .frame(width: 130, height: 105)
        .accessibilityHidden(true)
    }
}

struct StartPanel: View {
    let symbol: String
    let title: String
    let detail: String
    let actionTitle: String
    let actionSymbol: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            PaperStack(symbol: symbol).padding(.bottom, 6)
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(detail).font(.subheadline).foregroundStyle(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            Button(action: action) { Label(actionTitle, systemImage: actionSymbol) }
                .buttonStyle(PrimaryActionStyle(inverted: true))
                .frame(maxWidth: 360).padding(.top, 14)
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                Ink.wash
                ForEach(0..<4, id: \.self) { index in
                    Circle().stroke(.white.opacity(0.09), lineWidth: 1)
                        .frame(width: CGFloat(180 + index * 66))
                        .offset(y: -96)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

struct EmptyMessage: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            SymbolTile(symbol: symbol, size: 52).padding(.bottom, 4)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(20)
    }
}

/// Successes go away on their own. Failures stay readable until dismissed.
struct Notice: View {
    @Binding var text: String?
    var isError = false
    @State private var expanded = false

    var body: some View {
        if let message = text {
            HStack(spacing: 10) {
                Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? Ink.danger : Ink.good)
                Button { expanded = true } label: {
                    Text(message).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Show full message")
                Button { text = nil } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("Dismiss message")
            }
            .padding(.leading, 14).padding(.trailing, 2).padding(.vertical, 5)
            .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            .frame(maxWidth: 560).padding(.horizontal, 16).padding(.vertical, 8)
            .alert(isError ? "Something went wrong" : "Details", isPresented: $expanded) {
                Button("OK") { text = nil }
            } message: { Text(message) }
            .task(id: message) {
                UIAccessibility.post(notification: .announcement, argument: message)
                guard !isError else { return }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled && !expanded && text == message { text = nil }
            }
        }
    }
}
