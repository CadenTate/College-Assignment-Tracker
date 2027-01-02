import SwiftUI

#if canImport(UIKit)
import UIKit
typealias PlatformColor = UIColor
#else
import AppKit
typealias PlatformColor = NSColor
#endif

extension Color {
    /// Adapts to light/dark mode.
    init(light: UInt32, dark: UInt32) {
        func c(_ h: UInt32) -> PlatformColor {
            PlatformColor(red: CGFloat((h >> 16) & 0xFF) / 255, green: CGFloat((h >> 8) & 0xFF) / 255, blue: CGFloat(h & 0xFF) / 255, alpha: 1)
        }
        #if canImport(UIKit)
        self.init(UIColor { $0.userInterfaceStyle == .dark ? c(dark) : c(light) })
        #else
        self.init(NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? c(dark) : c(light) })
        #endif
    }
}

/// Calm-paper palette: warm neutrals, muted course colors, terracotta reserved for "this won't fit".
enum Theme {
    static let paper = Color(light: 0xFAF7F2, dark: 0x1B1815)
    static let ink = Color(light: 0x2B2724, dark: 0xF2EDE6)
    static let muted = Color(light: 0x6B635B, dark: 0xA79D93)
    static let hairline = Color(light: 0xE3DCD1, dark: 0x332E29)
    static let chip = Color(light: 0xEFE9E0, dark: 0x2A2622)
    static let warn = Color(light: 0xA8432A, dark: 0xE27B5E)
    static let slate = Color(light: 0x46627B, dark: 0x8FA9C0)
    static let done = Color(light: 0x6B9A7B, dark: 0x86B596)

    private static let courseColors = [
        Color(light: 0x2A6F6B, dark: 0x7DBDB5), Color(light: 0x7A5480, dark: 0xB995BE),
        Color(light: 0x80600F, dark: 0xD6AC63), Color(light: 0x3F6280, dark: 0x8FA9C0),
        Color(light: 0x9C4668, dark: 0xD98CA8), Color(light: 0x5F6B22, dark: 0xB3BD70),
        Color(light: 0x4F569E, dark: 0x9FA6E0), Color(light: 0x7A5A3C, dark: 0xC7A58A),
    ]
    /// Courses take colors in the order they first appear and keep them, so no two of up to eight current courses match.
    static func accent(for course: String?) -> Color {
        let key = "courseColorOrder", name = course ?? ""
        var order = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !order.contains(name) { order.append(name); UserDefaults.standard.set(order, forKey: key) }
        return courseColors[order.firstIndex(of: name)! % courseColors.count]
    }
}

extension Text {
    /// Bold, tightly tracked sans for titles.
    func display(_ style: Font.TextStyle) -> some View {
        font(.system(style, weight: .bold)).tracking(-0.8)
    }
}

extension View {
    /// Paper background for Form sheets.
    func paperForm() -> some View { scrollContentBackground(.hidden).background(Theme.paper) }
}

/// Left-aligned chips that wrap onto new lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: w, height: nil))     // wraps a chip wider than the row
            if x + sz.width > w, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxW = max(maxW, x - spacing)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

/// Shrinks slightly while pressed.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1).animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
