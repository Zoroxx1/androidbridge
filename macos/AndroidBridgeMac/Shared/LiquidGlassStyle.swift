import AppKit
import SwiftUI

/// Native macOS 26+ Liquid Glass surface helper (Stage 5).
///
/// - Uses native SwiftUI `.glassEffect` / `GlassEffectContainer` and AppKit `NSGlassEffectView` on macOS 26+.
/// - Automatically respects macOS Accessibility settings (`Reduce Transparency` and `Increase Contrast`).
/// - Gracefully falls back to `.ultraThinMaterial` / `NSVisualEffectView` on macOS 13–25.
/// - NEVER applied over live mirrored video (`MirrorView`, `scrcpy` video, or `WebcamFeedWindow`).
struct LiquidGlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isCapsule: Bool
    let tint: Color?
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let highContrast = reduceTransparency || contrast == .increased
        if highContrast {
            let fill = tint?.opacity(0.85) ?? Color(nsColor: .controlBackgroundColor)
            if isCapsule {
                content
                    .background(Capsule().fill(fill))
                    .overlay(Capsule().stroke(Color.primary.opacity(0.28), lineWidth: 1))
            } else {
                content
                    .background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fill))
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(Color.primary.opacity(0.28), lineWidth: 1))
            }
        } else if #available(macOS 26.0, *) {
            let baseGlass: Glass = {
                var g = Glass.regular
                if let tint { g = g.tint(tint) }
                return g
            }()
            if isCapsule {
                content
                    .contentShape(Capsule())
                    .glassEffect(baseGlass, in: .capsule)
            } else {
                content
                    .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .glassEffect(baseGlass, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            if isCapsule {
                content.background(
                    ZStack {
                        Capsule().fill(.ultraThinMaterial)
                        if let tint { Capsule().fill(tint.opacity(0.32)) }
                    }
                )
            } else {
                content.background(
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.ultraThinMaterial)
                        if let tint {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(tint.opacity(0.32))
                        }
                    }
                )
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
    func abLiquidGlass(
        cornerRadius: CGFloat = 12,
        isCapsule: Bool = false,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(LiquidGlassSurfaceModifier(
            cornerRadius: cornerRadius,
            isCapsule: isCapsule,
            tint: tint,
            interactive: interactive
        ))
    }
}

@MainActor
enum LiquidGlassAppKit {
    /// Wraps `innerContent` inside a native `NSGlassEffectView` (via `.contentView`) on macOS 26+
    /// when transparency is allowed, an opaque high-contrast view when Reduce Transparency /
    /// Increase Contrast is active, or an `NSVisualEffectView` on macOS 13–25.
    static func makeGlassContainer(frame: NSRect, cornerRadius: CGFloat, contentView innerContent: NSView? = nil) -> NSView {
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
            if let innerContent {
                innerContent.frame = v.bounds
                innerContent.autoresizingMask = [.width, .height]
                v.addSubview(innerContent)
            }
            return v
        }
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            glass.autoresizingMask = [.width, .height]
            if let innerContent {
                innerContent.frame = glass.bounds
                innerContent.autoresizingMask = [.width, .height]
                glass.contentView = innerContent
            }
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
        if let innerContent {
            innerContent.frame = vev.bounds
            innerContent.autoresizingMask = [.width, .height]
            vev.addSubview(innerContent)
        }
        return vev
    }
}
