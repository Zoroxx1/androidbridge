import AppKit
import SwiftUI

/// Native macOS 26+ Liquid Glass surface helper (Stage 5).
///
/// - Uses native SwiftUI `.glassEffect` / `GlassEffectContainer` and AppKit `NSGlassEffectView` on macOS 26+.
/// - Automatically respects macOS Accessibility settings (`Reduce Transparency` and `Increase Contrast`).
/// - Gracefully falls back to `.ultraThinMaterial` / `NSVisualEffectView` on macOS 14–25.
/// - NEVER applied over live mirrored video (`MirrorView`, `scrcpy` video, or `WebcamFeedWindow`).
struct LiquidGlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isCapsule: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let highContrast = reduceTransparency || contrast == .increased
        if highContrast {
            if isCapsule {
                content
                    .background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.28), lineWidth: 1))
            } else {
                content
                    .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(Color.primary.opacity(0.28), lineWidth: 1))
            }
        } else if #available(macOS 26.0, *) {
            if isCapsule {
                content.glassEffect(.regular, in: .capsule)
            } else {
                content.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            if isCapsule {
                content.background(.ultraThinMaterial, in: Capsule())
            } else {
                content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
    }
}

struct LiquidGlassContainer<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if !reduceTransparency && contrast != .increased, #available(macOS 26.0, *) {
            GlassEffectContainer {
                content()
            }
        } else {
            content()
        }
    }
}

extension View {
    func abLiquidGlass(cornerRadius: CGFloat = 12, isCapsule: Bool = false) -> some View {
        modifier(LiquidGlassSurfaceModifier(cornerRadius: cornerRadius, isCapsule: isCapsule))
    }
}

@MainActor
enum LiquidGlassAppKit {
    /// Returns a native `NSGlassEffectView` on macOS 26+ when transparency is allowed,
    /// an opaque high-contrast view when Reduce Transparency / Increase Contrast is active,
    /// or an `NSVisualEffectView` on macOS 14–25.
    static func makeGlassContainer(frame: NSRect, cornerRadius: CGFloat) -> NSView {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if reduce {
            let v = NSView(frame: frame)
            v.wantsLayer = true
            v.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            v.layer?.cornerRadius = cornerRadius
            v.layer?.borderWidth = 1.0
            v.layer?.borderColor = NSColor.separatorColor.cgColor
            v.autoresizingMask = [.width, .height]
            return v
        }
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.cornerRadius = cornerRadius
            glass.autoresizingMask = [.width, .height]
            return glass
        }
        let vev = NSVisualEffectView(frame: frame)
        vev.material = .hudWindow
        vev.blendingMode = .behindWindow
        vev.state = .active
        vev.wantsLayer = true
        vev.layer?.cornerRadius = cornerRadius
        vev.layer?.masksToBounds = true
        vev.autoresizingMask = [.width, .height]
        return vev
    }
}
