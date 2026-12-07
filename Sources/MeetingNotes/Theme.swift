import SwiftUI

import AppKit

/// Colours that follow light and dark mode. Dark is warm charcoal; light is warm paper.
enum NotesTheme {
    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }

    static let background = adaptive(light: rgb(250, 249, 246), dark: rgb(37, 37, 36))
    static let surface = background
    static let raised = adaptive(light: rgb(255, 255, 255), dark: rgb(47, 47, 46))
    /// Text and hairlines: near-black on light, white on dark. Use with opacity for quieter tones.
    static let ink = adaptive(light: rgb(28, 27, 25), dark: rgb(255, 255, 255))
    static let accent = adaptive(light: rgb(214, 128, 30), dark: rgb(245, 158, 56))
    static let meeting = accent  // calendar bars and "Now" use the app orange
    static let line = ink.opacity(0.09)
    static let shadow = adaptive(light: NSColor(white: 0, alpha: 0.10), dark: NSColor(white: 0, alpha: 0.4))
    static let heading = Font.system(size: 34, weight: .regular, design: .serif)
    static let spring = Animation.spring(response: 0.48, dampingFraction: 0.86)
}

/// The user's appearance choice, applied app-wide (windows, sheets, menus and text views).
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { self == .system ? "Match system" : self == .light ? "Light" : "Dark" }
    static let key = "appearance"
    static var current: Appearance { Appearance(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system }
    @MainActor static func apply(_ value: Appearance = current) {
        UserDefaults.standard.set(value.rawValue, forKey: key)
        NSApp.appearance = value == .system ? nil : NSAppearance(named: value == .light ? .aqua : .darkAqua)
    }
}

struct NotesPrimaryButton: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .foregroundStyle(NotesTheme.background).padding(.horizontal, 20).padding(.vertical, 12)
            .background(NotesTheme.ink.opacity(configuration.isPressed ? 0.8 : 0.95), in: RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : NotesTheme.spring, value: configuration.isPressed)
            .opacity(isEnabled ? 1 : 0.35)
    }
}

struct NotesSecondaryButton: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .medium))
            .foregroundStyle(NotesTheme.ink.opacity(0.85)).padding(.horizontal, 18).padding(.vertical, 11)
            .background(NotesTheme.ink.opacity(configuration.isPressed ? 0.1 : 0.035), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(NotesTheme.ink.opacity(0.14)))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : NotesTheme.spring, value: configuration.isPressed)
            .opacity(isEnabled ? 1 : 0.35)
    }
}

struct NotesCard: ViewModifier {
    var padding: CGFloat = 18
    func body(content: Content) -> some View {
        content.padding(padding).background(NotesTheme.raised.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(NotesTheme.line))
    }
}

extension View {
    func notesCard(padding: CGFloat = 18) -> some View { modifier(NotesCard(padding: padding)) }
}

struct NotesGlow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion || scenePhase != .active)) { timeline in
            let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let reach = hypot(size.width, size.height)
                let period = max(size.width, size.height) * 0.27
                let drift = CGFloat(sin(time / 17)) * period * 0.22
                context.addFilter(.blur(radius: period * 0.12))
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.rotate(by: .degrees(42))
                for index in -4...4 {
                    let x = CGFloat(index) * period + drift
                    let rect = CGRect(x: x, y: -reach / 2, width: period * 0.52, height: reach)
                    context.fill(Path(rect), with: .linearGradient(Gradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: NotesTheme.accent.opacity(0.65), location: 0.3),
                        .init(color: Color(red: 1, green: 0.77, blue: 0.43).opacity(0.7), location: 0.48),
                        .init(color: Color(red: 0.84, green: 0.36, blue: 0.12).opacity(0.6), location: 0.68),
                        .init(color: .clear, location: 1)]),
                        startPoint: CGPoint(x: rect.minX, y: 0), endPoint: CGPoint(x: rect.maxX, y: 0)))
                }
            }
            .mask(EllipticalGradient(stops: [.init(color: .black, location: 0.12), .init(color: .clear, location: 0.8)],
                center: UnitPoint(x: 0.68, y: 0.45), endRadiusFraction: 0.7))
        }.allowsHitTesting(false)
    }
}

struct ReadinessRow: View {
    let title: String
    let detail: String
    let ready: Bool
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 19)).foregroundStyle(ready ? NotesTheme.accent : NotesTheme.ink.opacity(0.35))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 15, weight: .medium))
                Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
