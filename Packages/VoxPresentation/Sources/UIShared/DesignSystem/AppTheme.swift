import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Per-App Brand & Spatial Tokens (Archetype: VS-003 × VS-005 / VoxPocket)
public enum AppTheme {
    // 1. 4pt Grid Scale (1:3:6 breathing ratio: xs=4, lg=16 card padding, xxl=24 section gap)
    public enum Space {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 20
        public static let xxl: CGFloat = 24
        public static let section: CGFloat = 32
    }

    // 2. Concentric Radii (innerRadius = max(4, outerRadius - padding))
    public enum Radius {
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 10
        public static let md: CGFloat = 16
        public static let lg: CGFloat = 24
    }

    // 3. Semantic Brand & Surface Palette (Borderless Luminance Tiers: L0 < L1 < L2)
    // Owner-Approved r7/v01: Clear Camellia Rose (#F45B69 light / #FF6B7A dark, 96%+ brightness +White Tint, zero black/gray mud)
    public static let camelliaLight = Color(.sRGB, red: 244.0 / 255.0, green: 91.0 / 255.0, blue: 105.0 / 255.0, opacity: 1.0)
    public static let camelliaDark = Color(.sRGB, red: 255.0 / 255.0, green: 107.0 / 255.0, blue: 122.0 / 255.0, opacity: 1.0)
    public static let camelliaTintLight = Color(.sRGB, red: 1.0, green: 240.0 / 255.0, blue: 242.0 / 255.0, opacity: 1.0)
    public static let camelliaTintDark = Color(.sRGB, red: 42.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, opacity: 1.0)

    #if os(macOS)
    public static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 107.0 / 255.0, blue: 122.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 244.0 / 255.0, green: 91.0 / 255.0, blue: 105.0 / 255.0, alpha: 1.0)
    })
    public static let accentTint = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 42.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 240.0 / 255.0, blue: 242.0 / 255.0, alpha: 1.0)
    })
    public static let surfacePrimary = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 9.0 / 255.0, green: 10.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 247.0 / 255.0, green: 248.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0)
    })
    public static let surfaceCard = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 19.0 / 255.0, green: 21.0 / 255.0, blue: 27.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })
    public static let surfaceElevated = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 29.0 / 255.0, green: 32.0 / 255.0, blue: 41.0 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 238.0 / 255.0, green: 240.0 / 255.0, blue: 244.0 / 255.0, alpha: 1.0)
    })
    #else
    public static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 107.0 / 255.0, blue: 122.0 / 255.0, alpha: 1.0)
            : UIColor(red: 244.0 / 255.0, green: 91.0 / 255.0, blue: 105.0 / 255.0, alpha: 1.0)
    })
    public static let accentTint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 42.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0, alpha: 1.0)
            : UIColor(red: 1.0, green: 240.0 / 255.0, blue: 242.0 / 255.0, alpha: 1.0)
    })
    public static let surfacePrimary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 9.0 / 255.0, green: 10.0 / 255.0, blue: 13.0 / 255.0, alpha: 1.0)
            : UIColor(red: 247.0 / 255.0, green: 248.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0)
    })
    public static let surfaceCard = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 19.0 / 255.0, green: 21.0 / 255.0, blue: 27.0 / 255.0, alpha: 1.0)
            : UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    })
    public static let surfaceElevated = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 29.0 / 255.0, green: 32.0 / 255.0, blue: 41.0 / 255.0, alpha: 1.0)
            : UIColor(red: 238.0 / 255.0, green: 240.0 / 255.0, blue: 244.0 / 255.0, alpha: 1.0)
    })
    #endif

    // 4. Motion Signatures (Emil Kowalski frequency rule: 1.0 critically damped default)
    public static let snappySpring = Animation.spring(response: 0.26, dampingFraction: 1.0)
    public static let gestureSpring = Animation.spring(response: 0.32, dampingFraction: 0.80)
}

/// Consolidated Typography Modifier (at most 4 levels per viewport)
public struct AppTextStyle: ViewModifier {
    public enum Role { case heroMetric, sectionTitle, bodyPrimary, captionMeta }
    let role: Role

    public init(_ role: Role) { self.role = role }

    public func body(content: Content) -> some View {
        switch role {
        case .heroMetric:
            content.font(.system(.largeTitle, design: .rounded, weight: .bold)).monospacedDigit()
        case .sectionTitle:
            content.font(.headline.bold())
        case .bodyPrimary:
            content.font(.body)
        case .captionMeta:
            content.font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

/// Signature Tactile ButtonStyle (micro-feedback press scale)
public struct AppPressableButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(AppTheme.snappySpring, value: configuration.isPressed)
    }
}
