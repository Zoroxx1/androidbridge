import AppKit
import Combine
import CoreImage
import ScreenCaptureKit
import SwiftUI

/// Native macOS 26+ Tahoe Liquid Glass surface & window lifecycle system.
///
/// - Uses native SwiftUI `.glassEffect` / `GlassEffectContainer` and AppKit `NSGlassEffectView` on macOS 26+.
/// - Automatically respects macOS Accessibility settings (`Reduce Transparency` and `Increase Contrast`).
/// - Gracefully falls back to `.ultraThinMaterial` / `NSVisualEffectView` on macOS 15.
/// - STRICT VIDEO INVARIANT: Never applied over live mirrored phone video (`scrcpy` / `MirrorView`)
///   or live webcam preview layers (`AVSampleBufferDisplayLayer`).
struct LiquidGlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isCapsule: Bool
    let tint: Color?
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var appearance = ABAppearance.shared

    func body(content: Content) -> some View {
        let highContrast = reduceTransparency || contrast == .increased || appearance.effectiveGlassIntensity == .solid
        if highContrast {
            let baseFill = Color(nsColor: .windowBackgroundColor)
            if isCapsule {
                content
                    .background(
                        ZStack {
                            Capsule().fill(baseFill)
                            if let tint { Capsule().fill(tint.opacity(0.32)) }
                        }
                    )
                    .overlay(Capsule().stroke(Color.primary.opacity(0.35), lineWidth: 1))
            } else {
                content
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(baseFill)
                            if let tint {
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(tint.opacity(0.32))
                            }
                        }
                    )
                    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(Color.primary.opacity(0.35), lineWidth: 1))
            }
        #if compiler(>=6.2)
        } else if #available(macOS 26.0, *) {
            let baseGlass: Glass = {
                var g = interactive ? Glass.regular.interactive() : Glass.regular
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
        #endif
        } else {
            if isCapsule {
                content
                    .background(
                        ZStack {
                            Capsule().fill(.ultraThinMaterial)
                            if let tint { Capsule().fill(tint.opacity(0.28)) }
                        }
                    )
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
            } else {
                content
                    .background(
                        ZStack {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.ultraThinMaterial)
                            if let tint {
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(tint.opacity(0.28))
                            }
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.28), Color.white.opacity(0.08)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.75
                            )
                    )
            }
        }
    }
}

struct LiquidGlassContainer<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    private let spacing: CGFloat
    private let content: () -> Content

    init(spacing: CGFloat = 8, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        #if compiler(>=6.2)
        if !reduceTransparency && contrast != .increased, #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

/// Translucent behind-window vibrancy backdrop for SwiftUI standard windows (Settings, Messages, Notifications).
private struct LiquidGlassWindowVisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .underWindowBackground
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct LiquidGlassWindowBackdropModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var appearance = ABAppearance.shared

    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased || appearance.effectiveGlassIntensity == .solid {
            content
                .background(Color(nsColor: .windowBackgroundColor))
                .tint(appearance.effectiveAccentColor)
        } else if #available(macOS 26.0, *) {
            // macOS 26+ windows live directly inside a single `.clear` `NSGlassEffectView` root
            // (and `NSPopover` provides its own shell) — zero extra blur or opaque root fill.
            content
                .background(Color.clear)
                .tint(appearance.effectiveAccentColor)
        } else {
            content.background(
                ZStack {
                    LiquidGlassWindowVisualEffect()
                        .ignoresSafeArea()
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.04),
                            Color.accentColor.opacity(0.02),
                            Color.clear,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .ignoresSafeArea()
                }
            )
            .tint(appearance.effectiveAccentColor)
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

    func abLiquidGlassCard(cornerRadius: CGFloat = 14, padding: CGFloat = 12, tint: Color? = nil) -> some View {
        self
            .padding(padding)
            .abLiquidGlass(cornerRadius: cornerRadius, tint: tint, interactive: false)
    }

    func abLiquidGlassWindow() -> some View {
        modifier(LiquidGlassWindowBackdropModifier())
    }

    func abSurfaceCard(
        cornerRadius: CGFloat = ABDesignTokens.Radius.card,
        tint: Color? = nil,
        borderTint: Color? = nil,
        isContent: Bool = false
    ) -> some View {
        modifier(ABSurfaceCardModifier(cornerRadius: cornerRadius, tint: tint, borderTint: borderTint, isContent: isContent))
    }

    func abHoverLift(scale: CGFloat = 1.02) -> some View {
        modifier(ABHoverLiftModifier(hoverScale: scale))
    }

    func rimHighlight(_ radius: CGFloat = ABRadius.card, topOpacity: Double = 0.30) -> some View {
        modifier(RimHighlight(radius: radius, topOpacity: topOpacity))
    }
}

// MARK: - Phase 5 Design System Tokens (152cbcb §1.3 & §3.1)

enum ABRadius {
    static let window: CGFloat = 16
    static let card: CGFloat = 12
    static let control: CGFloat = 8
    static let pill: CGFloat = 999
}

enum ABSpace {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let s: CGFloat = 12
    static let m: CGFloat = 16
    static let l: CGFloat = 20
    static let xl: CGFloat = 28
}

enum ABSurface {
    // Dynamic opacity ladder driven by ABAppearance.transparency (0.20...0.95, default 0.60).
    // Content/text surfaces stay >= 0.16 regardless of slider position.
    static func base(_ t: Double) -> Double { 0.04 * (1.0 - t) + 0.02 }
    static func card(_ t: Double) -> Double { max(0.025, 0.075 * (1.0 - t)) }
    static func cardHover(_ t: Double) -> Double { max(0.045, 0.11 * (1.0 - t)) }
    static func content(_ t: Double) -> Double { max(0.16, 0.45 * (1.0 - t)) }
    static let separator: Double = 0.080
}

struct RimHighlight: ViewModifier {
    var radius: CGFloat = ABRadius.card
    var topOpacity: Double = 0.30

    func body(content: Content) -> some View {
        content.overlay {
            Group {
                if radius >= ABRadius.pill {
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(topOpacity), .white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                } else {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(topOpacity), .white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                }
            }
            .allowsHitTesting(false)
        }
    }
}

enum AppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    var id: String { rawValue }
}

enum GlassIntensity: String, Codable, CaseIterable, Identifiable {
    case solid = "Solid"
    case liquid = "Liquid"
    case water = "Water"
    var id: String { rawValue }
}

enum BlurMode: String, Codable, CaseIterable, Identifiable {
    case system = "System blur (4 steps)"
    case continuous = "Continuous (Screen Recording)"
    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .system: return "System blur (4 steps)"
        case .continuous: return "Continuous (requires Screen Recording)"
        }
    }
}

enum AccentPreset: String, Codable, CaseIterable, Identifiable {
    case system = "System"
    case teal = "Teal"
    case cobalt = "Cobalt"
    case indigo = "Indigo"
    case plum = "Plum"
    case emerald = "Emerald"
    case coral = "Coral"
    var id: String { rawValue }

    var color: Color? {
        switch self {
        case .system: return nil
        case .teal: return ABDesignTokens.Colors.brandTeal
        case .cobalt: return ABDesignTokens.Colors.cobalt
        case .indigo: return ABDesignTokens.Colors.indigo
        case .plum: return ABDesignTokens.Colors.plum
        case .emerald: return ABDesignTokens.Colors.emerald
        case .coral: return ABDesignTokens.Colors.coral
        }
    }
}

enum BentoTile: String, Codable, CaseIterable, Identifiable {
    case mirror, dex, messages, alerts, calls, webcam, files, sendFile, sendTab, wirelessAdb
    var id: String { rawValue }

    var title: String {
        switch self {
        case .mirror: return "Screen Mirror"
        case .dex: return "Samsung DeX"
        case .messages: return "Messages"
        case .alerts: return "Alerts"
        case .calls: return "Calls"
        case .webcam: return "Webcam"
        case .files: return "Phone Files"
        case .sendFile: return "Send File"
        case .sendTab: return "Send Tab"
        case .wirelessAdb: return "Wireless ADB"
        }
    }

    var symbol: String {
        switch self {
        case .mirror: return "iphone.gen3"
        case .dex: return "desktopcomputer"
        case .messages: return "message.fill"
        case .alerts: return "bell.badge.fill"
        case .calls: return "phone.fill"
        case .webcam: return "video.fill"
        case .files: return "folder.fill"
        case .sendFile: return "arrow.up.doc.fill"
        case .sendTab: return "safari.fill"
        case .wirelessAdb: return "wifi"
        }
    }

    var accent: Color {
        switch self {
        case .mirror: return ABDesignTokens.Colors.brandTeal
        case .dex: return ABDesignTokens.Colors.indigo
        case .messages: return ABDesignTokens.Colors.cobalt
        case .alerts: return ABDesignTokens.Colors.plum
        case .calls: return ABDesignTokens.Colors.emerald
        case .webcam: return ABDesignTokens.Colors.amber
        case .files: return ABDesignTokens.Colors.cyanTeal
        case .sendFile: return ABDesignTokens.Colors.amber
        case .sendTab: return ABDesignTokens.Colors.brandTeal
        case .wirelessAdb: return ABDesignTokens.Colors.cyanTeal
        }
    }
}

enum FooterAction: String, Codable, CaseIterable, Identifiable {
    case settings, pairQR, reconnect, unpair, quit
    var id: String { rawValue }

    var title: String {
        switch self {
        case .settings: return "Settings"
        case .pairQR: return "Pair QR"
        case .reconnect: return "Reconnect"
        case .unpair: return "Unpair"
        case .quit: return "Quit"
        }
    }

    var symbol: String {
        switch self {
        case .settings: return "gearshape"
        case .pairQR: return "qrcode"
        case .reconnect: return "arrow.clockwise"
        case .unpair: return "link.badge.minus"
        case .quit: return "power"
        }
    }
}

struct CodableColor: Codable, Equatable, Hashable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double = 1.0

    init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = min(max(r, 0), 1)
        self.g = min(max(g, 0), 1)
        self.b = min(max(b, 0), 1)
        self.a = min(max(a, 0), 1)
    }

    init(_ color: Color) {
        let srgb = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.controlAccentColor.usingColorSpace(.sRGB)
        if let srgb {
            self.r = Double(srgb.redComponent)
            self.g = Double(srgb.greenComponent)
            self.b = Double(srgb.blueComponent)
            self.a = Double(srgb.alphaComponent)
        } else {
            self.r = 0.0
            self.g = 0.5
            self.b = 0.5
            self.a = 1.0
        }
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

struct TileForegroundContrast {
    let foreground: Color
    let secondaryForeground: Color
    let needsScrim: Bool
}

struct TileStyle: Codable, Equatable {
    var color: CodableColor? = nil
    var opacity: Double = 0.30

    var clampedOpacity: Double {
        min(max(opacity, 0.10), 0.85)
    }

    func resolvedContrast(colorScheme: ColorScheme) -> TileForegroundContrast? {
        guard let c = color else { return nil }
        let alpha = clampedOpacity
        let bg = colorScheme == .dark ? 0.14 : 0.86
        let effR = c.r * alpha + bg * (1.0 - alpha)
        let effG = c.g * alpha + bg * (1.0 - alpha)
        let effB = c.b * alpha + bg * (1.0 - alpha)

        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        let L = 0.2126 * linear(effR) + 0.7152 * linear(effG) + 0.0722 * linear(effB)
        let cWhite = (1.0 + 0.05) / (L + 0.05)
        if cWhite >= 4.5 {
            return TileForegroundContrast(
                foreground: .white,
                secondaryForeground: .white.opacity(0.78),
                needsScrim: false
            )
        }
        let cBlack = (L + 0.05) / 0.05
        if cBlack >= 4.5 {
            return TileForegroundContrast(
                foreground: .black,
                secondaryForeground: .black.opacity(0.70),
                needsScrim: false
            )
        }
        return TileForegroundContrast(
            foreground: .white,
            secondaryForeground: .white.opacity(0.84),
            needsScrim: true
        )
    }
}

struct BentoLayout: Codable, Equatable {
    var hero: Bool = true
    var primary: [BentoTile] = [.mirror, .dex]
    var quad: [BentoTile] = [.messages, .alerts, .calls, .webcam]
    var dock: [BentoTile] = [.files, .sendFile, .sendTab]
    var adbRow: Bool = true
    var footer: [FooterAction] = [.settings, .pairQR, .reconnect, .unpair, .quit]
    var footerIconsOnly: Bool = false
    var styles: [String: TileStyle] = [:]

    static let `default` = BentoLayout()

    enum CodingKeys: String, CodingKey {
        case hero, primary, quad, dock, adbRow, footer, footerIconsOnly, styles
    }

    init(
        hero: Bool = true,
        primary: [BentoTile] = [.mirror, .dex],
        quad: [BentoTile] = [.messages, .alerts, .calls, .webcam],
        dock: [BentoTile] = [.files, .sendFile, .sendTab],
        adbRow: Bool = true,
        footer: [FooterAction] = [.settings, .pairQR, .reconnect, .unpair, .quit],
        footerIconsOnly: Bool = false,
        styles: [String: TileStyle] = [:]
    ) {
        self.hero = hero
        self.primary = primary
        self.quad = quad
        self.dock = dock
        self.adbRow = adbRow
        self.footer = footer
        self.footerIconsOnly = footerIconsOnly
        self.styles = styles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.hero = try c.decodeIfPresent(Bool.self, forKey: .hero) ?? true
        self.primary = try c.decodeIfPresent([BentoTile].self, forKey: .primary) ?? [.mirror, .dex]
        self.quad = try c.decodeIfPresent([BentoTile].self, forKey: .quad) ?? [.messages, .alerts, .calls, .webcam]
        self.dock = try c.decodeIfPresent([BentoTile].self, forKey: .dock) ?? [.files, .sendFile, .sendTab]
        self.adbRow = try c.decodeIfPresent(Bool.self, forKey: .adbRow) ?? true
        self.footer = try c.decodeIfPresent([FooterAction].self, forKey: .footer) ?? [.settings, .pairQR, .reconnect, .unpair, .quit]
        self.footerIconsOnly = try c.decodeIfPresent(Bool.self, forKey: .footerIconsOnly) ?? false
        self.styles = try c.decodeIfPresent([String: TileStyle].self, forKey: .styles) ?? [:]
    }

    func style(for tile: BentoTile) -> TileStyle {
        styles[tile.rawValue] ?? TileStyle()
    }

    mutating func setStyle(_ style: TileStyle?, for tile: BentoTile) {
        if let style, style.color != nil {
            var sanitized = style
            sanitized.opacity = style.clampedOpacity
            styles[tile.rawValue] = sanitized
        } else {
            styles.removeValue(forKey: tile.rawValue)
        }
    }

    var hasCustomColors: Bool {
        styles.values.contains { $0.color != nil }
    }

    var hiddenTiles: [BentoTile] {
        let visible = Set(primary + quad + dock)
        return BentoTile.allCases.filter { tile in
            if tile == .wirelessAdb && adbRow { return false }
            return !visible.contains(tile)
        }
    }
}

@MainActor
final class ABAppearance: ObservableObject {
    static let shared = ABAppearance()

    private static let modeKey = "ab.appearanceMode.v1"
    private static let glassKey = "ab.glassIntensity.v1"
    private static let accentKey = "ab.accentPreset.v1"
    private static let customAccentKey = "ab.customAccent.v1"
    private static let transparencyKey = "ab.transparency.v1"
    private static let blurKey = "ab.blur.v1"
    private static let blurModeKey = "ab.blurMode.v1"
    private static let layoutKey = "ab.bentoLayout.v1"

    private var cancellables = Set<AnyCancellable>()

    @Published var mode: AppearanceMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
            ABWindowRegistry.shared.reapplyAll()
        }
    }

    @Published var glassIntensity: GlassIntensity {
        didSet {
            UserDefaults.standard.set(glassIntensity.rawValue, forKey: Self.glassKey)
            ABWindowRegistry.shared.reapplyAll()
        }
    }

    @Published var transparency: Double {
        didSet {
            let clamped = min(max(transparency, 0.20), 0.95)
            if clamped != transparency {
                transparency = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.transparencyKey)
        }
    }

    @Published var blur: Double {
        didSet {
            let clamped = min(max(blur, 0.0), 1.0)
            if clamped != blur {
                blur = clamped
                return
            }
            if blurMode == .system {
                let snapped = Self.snapSystemBlur(clamped)
                if abs(snapped - clamped) > 0.001 {
                    blur = snapped
                    return
                }
            }
            UserDefaults.standard.set(clamped, forKey: Self.blurKey)
        }
    }

    @Published var blurMode: BlurMode {
        didSet {
            UserDefaults.standard.set(blurMode.rawValue, forKey: Self.blurModeKey)
            if blurMode == .continuous {
                refreshScreenRecordingPermission()
            } else {
                blur = Self.snapSystemBlur(blur)
            }
            ABWindowRegistry.shared.reapplyAll()
        }
    }

    @Published private(set) var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()

    @Published var accentPreset: AccentPreset {
        didSet {
            UserDefaults.standard.set(accentPreset.rawValue, forKey: Self.accentKey)
        }
    }

    @Published var customAccent: CodableColor? {
        didSet {
            if let customAccent, let data = try? JSONEncoder().encode(customAccent) {
                UserDefaults.standard.set(data, forKey: Self.customAccentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.customAccentKey)
            }
        }
    }

    @Published var layout: BentoLayout {
        didSet {
            if let data = try? JSONEncoder().encode(layout) {
                UserDefaults.standard.set(data, forKey: Self.layoutKey)
            }
        }
    }

    private init() {
        let m = UserDefaults.standard.string(forKey: Self.modeKey).flatMap(AppearanceMode.init(rawValue:)) ?? .system
        let g = UserDefaults.standard.string(forKey: Self.glassKey).flatMap(GlassIntensity.init(rawValue:)) ?? .liquid
        let storedT = UserDefaults.standard.object(forKey: Self.transparencyKey) as? Double ?? 0.60
        let t = min(max(storedT, 0.20), 0.95)
        let storedB = UserDefaults.standard.object(forKey: Self.blurKey) as? Double ?? 0.50
        let bm = UserDefaults.standard.string(forKey: Self.blurModeKey).flatMap(BlurMode.init(rawValue:)) ?? .system
        let b = bm == .system ? Self.snapSystemBlur(min(max(storedB, 0.0), 1.0)) : min(max(storedB, 0.0), 1.0)
        let a = UserDefaults.standard.string(forKey: Self.accentKey).flatMap(AccentPreset.init(rawValue:)) ?? .system
        let ca: CodableColor? = {
            guard let data = UserDefaults.standard.data(forKey: Self.customAccentKey) else { return nil }
            return try? JSONDecoder().decode(CodableColor.self, from: data)
        }()
        let l: BentoLayout = {
            guard let data = UserDefaults.standard.data(forKey: Self.layoutKey),
                  let decoded = try? JSONDecoder().decode(BentoLayout.self, from: data) else {
                return .default
            }
            return decoded
        }()
        self.mode = m
        self.glassIntensity = g
        self.transparency = t
        self.blur = b
        self.blurMode = bm
        self.accentPreset = a
        self.customAccent = ca
        self.layout = l

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshScreenRecordingPermission()
            }
        }

        objectWillChange
            .debounce(for: .milliseconds(16), scheduler: RunLoop.main)
            .sink { _ in
                Task { @MainActor in
                    ABWindowRegistry.shared.reapplyAll()
                }
            }
            .store(in: &cancellables)
    }

    var effectiveGlassIntensity: GlassIntensity {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            return .solid
        }
        return glassIntensity
    }

    var effectiveAccentColor: Color {
        customAccent?.swiftUIColor ?? accentPreset.color ?? .accentColor
    }

    var nsAppearance: NSAppearance? {
        switch mode {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var effectiveTransparency: Double {
        let base = min(max(transparency, 0.20), 0.95)
        switch effectiveGlassIntensity {
        case .solid: return 0.20
        case .liquid: return base
        case .water: return min(0.95, base + 0.12)
        }
    }

    var glassTintAlpha: Double {
        switch effectiveGlassIntensity {
        case .solid: return 0.96
        case .liquid: return (1.0 - effectiveTransparency) * 0.075
        case .water: return (1.0 - effectiveTransparency) * 0.035
        }
    }

    var surfaceOpacityMultiplier: Double {
        switch effectiveGlassIntensity {
        case .solid: return 1.0
        case .liquid: return 1.0
        case .water: return 0.65
        }
    }

    static func windowTintColor(
        glassIntensity: GlassIntensity,
        transparency t: Double,
        appearance: NSAppearance
    ) -> NSColor {
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        if glassIntensity == .solid {
            return dark
                ? NSColor(calibratedWhite: 0.12, alpha: 0.96)
                : NSColor(calibratedWhite: 0.96, alpha: 0.96)
        }
        let scale = glassIntensity == .water ? 0.50 : 1.0
        let a = (1.0 - min(max(t, 0.20), 0.95)) * (dark ? 0.075 : 0.045) * scale
        return dark
            ? NSColor.white.withAlphaComponent(a)
            : NSColor.black.withAlphaComponent(a)
    }

    func resetLayout() {
        layout = .default
        UserDefaults.standard.removeObject(forKey: Self.layoutKey)
    }

    func resetAllTileColors() {
        layout.styles.removeAll()
    }

    var effectiveBlurMode: BlurMode {
        if effectiveGlassIntensity == .solid { return .system }
        if blurMode == .continuous && hasScreenRecordingPermission {
            return .continuous
        }
        return .system
    }

    func refreshScreenRecordingPermission() {
        let granted = CGPreflightScreenCaptureAccess()
        if granted != hasScreenRecordingPermission {
            hasScreenRecordingPermission = granted
            ABWindowRegistry.shared.reapplyAll()
        }
    }

    func requestScreenRecordingAccess() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        refreshScreenRecordingPermission()
    }

    static func snapSystemBlur(_ value: Double) -> Double {
        let b = min(max(value, 0.0), 1.0)
        if b < 0.20 { return 0.10 }
        if b < 0.45 { return 0.32 }
        if b < 0.70 { return 0.58 }
        return 0.85
    }

    static func systemMaterial(for blur: Double) -> NSVisualEffectView.Material {
        let b = min(max(blur, 0.0), 1.0)
        if b < 0.20 { return .contentBackground }
        if b < 0.45 { return .underWindowBackground }
        if b < 0.70 { return .sidebar }
        return .hudWindow
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    func applyGlassProperties(to glass: NSGlassEffectView) {
        let intensity = effectiveGlassIntensity
        let solid = intensity == .solid
        let effT = effectiveTransparency
        let useContinuous = effectiveBlurMode == .continuous
        let systemRegularFrost = !useContinuous && blur >= 0.45 && intensity != .water
        glass.style = (solid || systemRegularFrost) ? .regular : .clear
        glass.cornerRadius = ABRadius.window
        glass.tintColor = NSColor(name: nil) { app in
            Self.windowTintColor(glassIntensity: intensity, transparency: effT, appearance: app)
        }
    }
    #endif

    /// Mutates window appearance and glass root in place without rebuilding view hierarchies.
    func apply(to window: NSWindow) {
        if window is NSPanel || window.title == "AndroidBridge Webcam Feed" {
            return
        }

        window.appearance = nsAppearance
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true

        let solid = effectiveGlassIntensity == .solid
        let label = window.title.isEmpty ? "Untitled" : window.title

        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            window.isOpaque = solid
            window.backgroundColor = solid ? .windowBackgroundColor : .clear
            window.hasShadow = true

            if let glass = window.contentView as? NSGlassEffectView {
                applyGlassProperties(to: glass)
                if let hosted = glass.contentView {
                    hosted.wantsLayer = true
                    hosted.layer?.backgroundColor = NSColor.clear.cgColor
                    hosted.layer?.isOpaque = false
                }
                let styleTag = solid ? "regular(solid)" : (glass.style == .regular ? "regular(\(glassIntensity.rawValue))" : "clear(\(glassIntensity.rawValue))")
                let loggedAlpha = solid ? 0.96 : glassTintAlpha
                NSLog("ABLAYER %@ root=NSGlassEffectView style=%@ tint=%.3f mode=%@", label, styleTag, loggedAlpha, mode.rawValue)
            } else {
                let rootType = window.contentView.map { String(describing: type(of: $0)) } ?? "nil"
                NSLog("ABLAYER %@ root=%@ style=%@ tint=%.3f mode=%@", label, rootType, solid ? "solid-non-glass" : "non-glass", 0.0, mode.rawValue)
            }
        } else {
            if let vev = window.contentView as? NSVisualEffectView {
                vev.material = solid ? .windowBackground : Self.systemMaterial(for: blur)
                vev.state = .followsWindowActiveState
            }
            window.isOpaque = solid
            window.backgroundColor = solid ? .windowBackgroundColor : .clear
            let rootType = window.contentView.map { String(describing: type(of: $0)) } ?? "nil"
            NSLog("ABLAYER %@ root=%@ style=%@ tint=%.3f mode=%@", label, rootType, solid ? "solid-vev" : "vev", 0.0, mode.rawValue)
        }
        #else
        if let vev = window.contentView as? NSVisualEffectView {
            vev.material = solid ? .windowBackground : Self.systemMaterial(for: blur)
            vev.state = .followsWindowActiveState
        }
        window.isOpaque = solid
        window.backgroundColor = solid ? .windowBackgroundColor : .clear
        let rootType = window.contentView.map { String(describing: type(of: $0)) } ?? "nil"
        NSLog("ABLAYER %@ root=%@ style=%@ tint=%.3f mode=%@", label, rootType, solid ? "solid-vev" : "vev", 0.0, mode.rawValue)
        #endif

        ABContinuousBackdropController.shared.syncWindow(window)
        window.invalidateShadow()
        window.contentView?.needsDisplay = true
    }
}

@MainActor
final class ABWindowBackdropContainerView: NSView {
    let backdropImageView: NSImageView = {
        let iv = NSImageView()
        iv.imageScaling = .scaleAxesIndependently
        iv.isHidden = true
        iv.autoresizingMask = [.width, .height]
        return iv
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        autoresizingMask = [.width, .height]
        backdropImageView.frame = bounds
        addSubview(backdropImageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setContentChild(_ innerContent: NSView) {
        innerContent.frame = bounds
        innerContent.autoresizingMask = [.width, .height]
        addSubview(innerContent, positioned: .above, relativeTo: backdropImageView)
    }
}

@MainActor
final class ABContinuousBackdropController {
    static let shared = ABContinuousBackdropController()

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var observedWindows = NSHashTable<NSWindow>.weakObjects()
    private var observedWindowNumbers = Set<Int>()
    private var windowObservers: [Int: [NSObjectProtocol]] = [:]
    private var moveWorkItems: [Int: DispatchWorkItem] = [:]
    private var refreshTimer: Timer?
    private var workspaceObserversInstalled = false

    private init() {}

    func syncWindow(_ window: NSWindow) {
        guard !(window is NSPanel),
              window.title != "AndroidBridge Webcam Feed",
              window.title != "AndroidBridge Webcam" else { return }

        registerObserversIfNeeded(for: window)

        let appearance = ABAppearance.shared
        let container = backdropContainer(in: window)
        guard appearance.effectiveBlurMode == .continuous,
              appearance.effectiveGlassIntensity != .solid,
              window.isVisible,
              !window.isMiniaturized else {
            container?.backdropImageView.isHidden = true
            container?.backdropImageView.image = nil
            updateTimerState()
            return
        }

        container?.backdropImageView.isHidden = false
        updateTimerState()
        captureNow(for: window)
    }

    private func backdropContainer(in window: NSWindow) -> ABWindowBackdropContainerView? {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), let glass = window.contentView as? NSGlassEffectView {
            return glass.contentView as? ABWindowBackdropContainerView
        }
        #endif
        return window.contentView?.subviews.compactMap { $0 as? ABWindowBackdropContainerView }.first
    }

    private func registerObserversIfNeeded(for window: NSWindow) {
        observedWindows.add(window)
        let num = window.windowNumber
        if !observedWindowNumbers.contains(num) {
            observedWindowNumbers.insert(num)
            let nc = NotificationCenter.default
            var tokens: [NSObjectProtocol] = []
            tokens.append(nc.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, let window else { return }
                    self.scheduleDebouncedCapture(for: window)
                }
            })
            tokens.append(nc.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, let window else { return }
                    self.captureNow(for: window)
                }
            })
            tokens.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                Task { @MainActor in
                    guard let self, let window else { return }
                    self.syncWindow(window)
                }
            })
            tokens.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.updateTimerState()
                }
            })
            tokens.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.unregisterWindow(window)
                }
            })
            windowObservers[num] = tokens
        }

        if !workspaceObserversInstalled {
            workspaceObserversInstalled = true
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAllActive()
                }
            }
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.desktop"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshAllActive()
                }
            }
        }
    }

    private func unregisterWindow(_ window: NSWindow) {
        let num = window.windowNumber
        // Remove all NotificationCenter observer tokens for this window
        if let tokens = windowObservers.removeValue(forKey: num) {
            let nc = NotificationCenter.default
            for token in tokens {
                nc.removeObserver(token)
            }
        }
        observedWindowNumbers.remove(num)
        observedWindows.remove(window)
        // Cancel any pending move work item
        moveWorkItems[num]?.cancel()
        moveWorkItems.removeValue(forKey: num)
        // Release the backdrop image
        if let container = backdropContainer(in: window) {
            container.backdropImageView.image = nil
            container.backdropImageView.isHidden = true
        }
        updateTimerState()
    }

    private func scheduleDebouncedCapture(for window: NSWindow) {
        guard ABAppearance.shared.effectiveBlurMode == .continuous else { return }
        let num = window.windowNumber
        moveWorkItems[num]?.cancel()
        let work = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window else { return }
            self.captureNow(for: window)
        }
        moveWorkItems[num] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func updateTimerState() {
        let shouldRun = ABAppearance.shared.effectiveBlurMode == .continuous
            && observedWindows.allObjects.contains { $0.isVisible && $0.isKeyWindow && !$0.isMiniaturized }

        if shouldRun && refreshTimer == nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshKeyWindowsOnTick()
                }
            }
        } else if !shouldRun {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func refreshKeyWindowsOnTick() {
        guard ABAppearance.shared.effectiveBlurMode == .continuous else {
            updateTimerState()
            return
        }
        for win in observedWindows.allObjects where win.isVisible && win.isKeyWindow && !win.isMiniaturized {
            captureNow(for: win)
        }
    }

    private func refreshAllActive() {
        guard ABAppearance.shared.effectiveBlurMode == .continuous else { return }
        for win in observedWindows.allObjects where win.isVisible && !win.isMiniaturized {
            captureNow(for: win)
        }
    }

    private func captureNow(for window: NSWindow) {
        guard ABAppearance.shared.effectiveBlurMode == .continuous,
              CGPreflightScreenCaptureAccess(),
              window.isVisible,
              !window.isMiniaturized,
              window.windowNumber > 0,
              let container = backdropContainer(in: window) else { return }

        let blurRatio = ABAppearance.shared.blur
        let radius = 6.0 + blurRatio * 42.0
        let winID = CGWindowID(window.windowNumber)
        let winFrame = window.frame
        guard let screen = window.screen ?? NSScreen.main,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return }
        let screenFrame = screen.frame
        let localRect = CGRect(
            x: winFrame.minX - screenFrame.minX,
            y: screenFrame.maxY - winFrame.maxY,
            width: winFrame.width,
            height: winFrame.height
        ).intersection(CGRect(origin: .zero, size: screenFrame.size))
        guard localRect.width >= 2, localRect.height >= 2 else { return }

        let targetSize = winFrame.size
        let context = ciContext

        Task { @MainActor [weak window, weak container] in
            guard let window, let container, window.isVisible else { return }
            do {
                let outCG = try await Self.captureAndBlurCGImage(
                    displayID: displayID,
                    winID: winID,
                    localRect: localRect,
                    radius: radius,
                    context: context
                )
                guard let outCG,
                      ABAppearance.shared.effectiveBlurMode == .continuous else { return }
                container.backdropImageView.image = NSImage(cgImage: outCG, size: targetSize)
                container.backdropImageView.isHidden = false
            } catch {
                ABAppearance.shared.refreshScreenRecordingPermission()
            }
        }
    }

    private nonisolated static func captureAndBlurCGImage(
        displayID: CGDirectDisplayID,
        winID: CGWindowID,
        localRect: CGRect,
        radius: Double,
        context: CIContext
    ) async throws -> CGImage? {
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = shareable.displays.first(where: { $0.displayID == displayID }) else { return nil }
        let excluded = shareable.windows.filter { $0.windowID == winID }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = localRect
        cfg.width = max(2, Int(localRect.width))
        cfg.height = max(2, Int(localRect.height))
        cfg.showsCursor = false

        let rawCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let ci = CIImage(cgImage: rawCG)
        let extent = ci.extent
        let blurred = ci
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
        let tuned = blurred.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1.05,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 1.0,
        ])
        return context.createCGImage(tuned, from: extent)
    }
}

@MainActor
final class ABWindowRegistry {
    static let shared = ABWindowRegistry()

    private let table = NSHashTable<NSWindow>.weakObjects()
    private var hooks: [ObjectIdentifier: () -> Void] = [:]

    private init() {}

    func add(_ window: NSWindow, onApply: (() -> Void)? = nil) {
        if window is NSPanel || window.title == "AndroidBridge Webcam Feed" {
            return
        }
        table.add(window)
        if let onApply {
            hooks[ObjectIdentifier(window)] = onApply
            onApply()
        }
        ABAppearance.shared.apply(to: window)
    }

    func reapplyAll() {
        let activeWindows = table.allObjects
        let liveIDs = Set(activeWindows.map { ObjectIdentifier($0) })
        hooks = hooks.filter { liveIDs.contains($0.key) }
        for window in activeWindows {
            ABAppearance.shared.apply(to: window)
            hooks[ObjectIdentifier(window)]?()
        }
        MenuBarManager.shared?.refreshAppearance()
    }
}

/// Shared design tokens aligning macOS and Android across brand, semantic status, spacing, and radii.
enum ABDesignTokens {
    enum Colors {
        static let brandTeal = Color(red: 0.0, green: 0.537, blue: 0.482)       // #00897B
        static let brandTealDeep = Color(red: 0.0, green: 0.412, blue: 0.361)   // #00695C
        static let cobalt = Color(red: 0.082, green: 0.396, blue: 0.753)        // #1565C0
        static let emerald = Color(red: 0.145, green: 0.635, blue: 0.310)       // #25A24F
        static let amber = Color(red: 0.902, green: 0.518, blue: 0.0)           // #E68400
        static let coral = Color(red: 0.820, green: 0.180, blue: 0.180)         // #D12E2E
        static let indigo = Color(red: 0.220, green: 0.286, blue: 0.671)        // #3849AB
        static let plum = Color(red: 0.455, green: 0.176, blue: 0.643)          // #742DA4
        static let cyanTeal = Color(red: 0.0, green: 0.486, blue: 0.545)        // #007C8B
    }

    enum Spacing {
        static let xs: CGFloat = ABSpace.xxs
        static let sm: CGFloat = ABSpace.xs
        static let md: CGFloat = ABSpace.s
        static let lg: CGFloat = ABSpace.m
        static let xl: CGFloat = ABSpace.xl
    }

    enum Radius {
        static let sm: CGFloat = ABRadius.control
        static let md: CGFloat = 10
        static let card: CGFloat = ABRadius.card
        static let window: CGFloat = ABRadius.window
        static let bubble: CGFloat = 14
    }
}

struct ABSurfaceCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let borderTint: Color?
    var isContent: Bool = false

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var appearance = ABAppearance.shared

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let solidFallback = reduceTransparency || contrast == .increased || appearance.effectiveGlassIntensity == .solid
        let t = appearance.effectiveTransparency
        let mult = appearance.surfaceOpacityMultiplier
        let fillAlpha = isContent ? ABSurface.content(t) : ABSurface.card(t) * mult

        if solidFallback {
            content
                .background(
                    ZStack {
                        shape.fill(Color(nsColor: .windowBackgroundColor))
                        if let tint {
                            shape.fill(tint.opacity(0.18))
                        }
                    }
                )
                .overlay(
                    shape.strokeBorder(borderTint ?? Color.primary.opacity(0.24), lineWidth: 1.0)
                )
        } else {
            content
                .background(
                    ZStack {
                        shape.fill(Color.white.opacity(fillAlpha))
                        if let tint {
                            shape.fill(tint.opacity(0.14 * mult))
                        }
                    }
                )
                .rimHighlight(cornerRadius, topOpacity: borderTint != nil ? 0.34 : 0.28)
        }
    }
}

@MainActor
private final class ABHoverTracker: ObservableObject {
    @Published var isHovered = false
}

struct ABHoverLiftModifier: ViewModifier {
    let hoverScale: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var hover = ABHoverTracker()

    func body(content: Content) -> some View {
        content
            .scaleEffect(!reduceMotion && hover.isHovered ? hoverScale : 1.0)
            .brightness(hover.isHovered ? 0.04 : 0.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hover.isHovered)
            .onHover { hovering in
                hover.isHovered = hovering
            }
    }
}

/// Consistent circular monogram or contact photo badge for Messages, Calls, and headers.
struct ABAvatarView: View {
    let name: String
    let photo: NSImage?
    var size: CGFloat = 34

    private static let palette: [Color] = [
        ABDesignTokens.Colors.brandTeal,
        ABDesignTokens.Colors.cobalt,
        ABDesignTokens.Colors.plum,
        ABDesignTokens.Colors.cyanTeal,
        ABDesignTokens.Colors.indigo,
        ABDesignTokens.Colors.amber,
    ]

    private var initials: String {
        let parts = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        if let first = parts.first {
            if parts.count > 1, let last = parts.last,
               let f = first.first, let l = last.first {
                return "\(f)\(l)".uppercased()
            }
            if let f = first.first, f.isLetter {
                return String(f).uppercased()
            }
        }
        return "#"
    }

    private var fillColor: Color {
        var hash = 0
        for scalar in name.unicodeScalars {
            hash = (hash &* 31) &+ Int(scalar.value)
        }
        let idx = abs(hash) % Self.palette.count
        return Self.palette[idx]
    }

    var body: some View {
        if let photo {
            Image(nsImage: photo)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        } else {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [fillColor.opacity(0.95), fillColor.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                if initials == "#" {
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Text(initials)
                        .font(.system(size: size * 0.40, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

/// Semantic connection/feature status pill with crisp status dot.
struct ABStatusPill: View {
    let label: String
    let isActive: Bool
    var activeColor: Color = ABDesignTokens.Colors.brandTeal

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(isActive ? Color(red: 0.42, green: 0.96, blue: 0.65) : Color.white.opacity(0.65))
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(
            Capsule().fill(isActive ? activeColor : Color.secondary.opacity(0.55))
        )
    }
}

@MainActor
enum LiquidGlassAppKit {
    /// Wraps `innerContent` inside a native `NSGlassEffectView` on macOS 26+ when transparency is allowed,
    /// an opaque high-contrast view when Reduce Transparency / Increase Contrast is active, or an
    /// `NSVisualEffectView` on macOS 15.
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
        #if compiler(>=6.2)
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
        #endif
        let vev = NSVisualEffectView(frame: frame)
        vev.material = .hudWindow
        vev.blendingMode = .behindWindow
        vev.state = .active
        vev.wantsLayer = true
        vev.layer?.cornerRadius = cornerRadius
        vev.layer?.masksToBounds = true
        vev.layer?.borderWidth = 0.75
        vev.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        vev.autoresizingMask = [.width, .height]
        if let innerContent {
            innerContent.frame = vev.bounds
            innerContent.autoresizingMask = [.width, .height]
            vev.addSubview(innerContent)
        }
        return vev
    }

    /// Layer hierarchy instrumentation (e0090db §1.1) to pinpoint any opaque fill painting over glass.
    static func auditLayers(_ root: NSView, tag: String, depth: Int = 0) {
        #if DEBUG
        guard depth < 12 else { return }
        let bg = (root.layer?.backgroundColor).map { "\($0)" } ?? "nil"
        NSLog("ABLAYER \(tag) \(String(repeating: "  ", count: depth))\(type(of: root)) opaque=\(root.isOpaque) bg=\(bg) alpha=\(root.alphaValue)")
        root.subviews.forEach { auditLayers($0, tag: tag, depth: depth + 1) }
        #endif
    }

    /// Creates a behind-window Liquid Glass root view for AppKit `NSWindow`s:
    /// `NSGlassEffectView` with `.clear` + light/dark whisper tint on macOS 26+, `NSVisualEffectView`
    /// ONLY on macOS 15, or solid `NSColor.windowBackgroundColor` when Solid preset / Reduce Transparency /
    /// Increase Contrast is enabled. Never used over live video surfaces (Mirror / DeX / Webcam Feed).
    static func makeWindowBackground(frame: NSRect, contentView innerContent: NSView? = nil) -> NSView {
        let hostContainer = ABWindowBackdropContainerView(frame: frame)
        if let innerContent {
            innerContent.wantsLayer = true
            innerContent.layer?.backgroundColor = NSColor.clear.cgColor
            innerContent.layer?.isOpaque = false
            hostContainer.setContentChild(innerContent)
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            // Always root in NSGlassEffectView on macOS 26+ so Solid/Liquid/Water & Blur mutate in place.
            let glass = NSGlassEffectView(frame: frame)
            ABAppearance.shared.applyGlassProperties(to: glass)
            glass.autoresizingMask = [.width, .height]
            hostContainer.frame = glass.bounds
            glass.contentView = hostContainer
            return glass
        }
        #endif
        let intensity = ABAppearance.shared.effectiveGlassIntensity
        let vev = NSVisualEffectView(frame: frame)
        vev.material = intensity == .solid ? .windowBackground : ABAppearance.systemMaterial(for: ABAppearance.shared.blur)
        vev.blendingMode = .behindWindow
        vev.state = .followsWindowActiveState
        vev.autoresizingMask = [.width, .height]
        hostContainer.frame = vev.bounds
        vev.addSubview(hostContainer)
        return vev
    }

    static func configureGlassWindowAppearance(_ window: NSWindow) {
        ABAppearance.shared.apply(to: window)
    }

    static func applyGlassWindowRoot(to window: NSWindow, contentView innerContent: NSView) {
        configureGlassWindowAppearance(window)
        let frame = window.contentLayoutRect
        window.contentView = makeWindowBackground(frame: frame, contentView: innerContent)
    }

    static func makeGlassWindowController<Content: View>(rootView: Content) -> NSViewController {
        GlassHostingContainerController(rootView: rootView)
    }
}

@MainActor
private final class GlassHostingContainerController<Content: View>: NSViewController {
    private let hosting: NSHostingController<Content>

    init(rootView: Content) {
        let hc = NSHostingController(rootView: rootView)
        hc.sizingOptions = [.minSize]
        hc.view.wantsLayer = true
        hc.view.layer?.backgroundColor = NSColor.clear.cgColor
        hc.view.layer?.isOpaque = false
        self.hosting = hc
        super.init(nibName: nil, bundle: nil)
        addChild(hc)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        self.view = LiquidGlassAppKit.makeWindowBackground(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            contentView: hosting.view
        )
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        hosting.view.wantsLayer = true
        hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.view.layer?.isOpaque = false
        if let win = self.view.window {
            ABWindowRegistry.shared.add(win)
        }
        LiquidGlassAppKit.auditLayers(self.view, tag: String(describing: Content.self))
    }
}

/// Coordinates `LSUIElement` (`.accessory` <-> `.regular`) activation policy across all standard
/// `NSWindow`s (`NotificationsPanel`, `DialerPanel`, `WebcamControlPanel`, `SmsWindow`,
/// `PhoneFilesWindow`, `WebcamFeedWindow`, `SettingsWindowController`) so that:
///  1. Every window supports Close, Yellow Minimize-to-Dock, Zoom/Resize, and Native Fullscreen.
///  2. `NSApp` remains `.regular` (with a Dock icon) while ANY managed window is visible OR
///     miniaturized in the Dock — preventing macOS from disabling the yellow minimize button
///     or stranding minimized windows.
///  3. `NSApp` cleanly returns to `.accessory` (menu-bar-only) when the last managed window closes.
@MainActor
final class AppVisibilityCoordinator: NSObject {
    static let shared = AppVisibilityCoordinator()

    private let managedWindows = NSHashTable<NSWindow>.weakObjects()
    private var observedWindows = Set<ObjectIdentifier>()

    /// Set to true while a standard window is being presented (between activation-policy
    /// change and the window becoming key). Prevents `reconcileActivationPolicy()` from
    /// flipping to `.accessory` mid-presentation, which causes macOS to jump Spaces back
    /// to Desktop 1 / Home Screen when clicking a feature (e.g., Messages).
    private var presentationInFlight = false

    private override init() {
        super.init()
    }

    func configureStandardWindow(
        _ window: NSWindow,
        autosaveName: String,
        minSize: NSSize,
        initialSize: NSSize
    ) {
        applyWindowBehavior(to: window, replaceStyleMask: true)
        window.minSize = minSize

        let hasSavedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame \(autosaveName)") != nil
        if !hasSavedFrame {
            window.setContentSize(initialSize)
            window.center()
        }
        register(window, autosaveName: autosaveName, minSize: minSize)
    }

    func register(_ window: NSWindow, autosaveName: String? = nil, minSize: NSSize? = nil) {
        applyWindowBehavior(to: window, replaceStyleMask: false)
        if let minSize {
            window.minSize = minSize
        }
        if let autosaveName, !autosaveName.isEmpty {
            window.setFrameAutosaveName(autosaveName)
        }
        managedWindows.add(window)
        ABWindowRegistry.shared.add(window)

        let id = ObjectIdentifier(window)
        if !observedWindows.contains(id) {
            observedWindows.insert(id)
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.willCloseNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didMiniaturizeNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didDeminiaturizeNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    func unregister(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        observedWindows.remove(id)
        let nc = NotificationCenter.default
        nc.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        nc.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: window)
        nc.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: window)
        nc.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
        managedWindows.remove(window)
    }

    private func applyWindowBehavior(to window: NSWindow, replaceStyleMask: Bool) {
        let preserveChrome = !(window is NSPanel)
        if let panel = window as? NSPanel {
            // Strictly for non-activating floating HUDs & chips (ActiveCallHUD, CastControlBar, DragReadyChip):
            // zero traffic lights (no .closable/.titled forced here), float over full-screen Spaces.
            panel.styleMask.insert(.nonactivatingPanel)
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.hidesOnDeactivate = false
            panel.level = .floating
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        } else {
            let baseMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            if replaceStyleMask {
                window.styleMask = baseMask
            } else {
                window.styleMask.insert(baseMask)
            }
            window.level = .normal
            window.collectionBehavior = [.managed, .moveToActiveSpace, .fullScreenPrimary, .participatesInCycle]
        }
        window.isReleasedWhenClosed = false
        window.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        // MUST apply AFTER styleMask assignment so AppKit never resets titleVisibility to .visible!
        if preserveChrome {
            let isVideoFeedWindow = window.title == "AndroidBridge Webcam Feed"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
            if !isVideoFeedWindow {
                window.appearance = ABAppearance.shared.nsAppearance
            }
        }
    }

    func applyAppearanceAndGlassToAllWindows() {
        ABWindowRegistry.shared.reapplyAll()
    }

    func present(_ window: NSWindow, autosaveName: String? = nil, minSize: NSSize? = nil) {
        MenuBarManager.shared?.closePopover()
        register(window, autosaveName: autosaveName, minSize: minSize)
        ABAppearance.shared.apply(to: window)

        if window is NSPanel {
            DispatchQueue.main.async {
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
                window.orderFrontRegardless()
            }
            return
        }

        presentationInFlight = true

        DispatchQueue.main.async {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            ABAppearance.shared.apply(to: window)
            // Show the window FIRST so WindowServer anchors to the active Space before promoting & activating.
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = true
            window.standardWindowButton(.zoomButton)?.isEnabled = true
            self.presentationInFlight = false
            self.reconcileActivationPolicy()
        }
    }

    func presentWindow(_ window: NSWindow) {
        present(window)
    }

    @discardableResult
    func restoreMinimizedWindowsIfNeeded() -> Bool {
        let minimized = managedWindows.allObjects.filter { $0.isMiniaturized }
        guard let target = minimized.first else {
            if let visible = managedWindows.allObjects.first(where: { $0.isVisible }) {
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
                NSApp.activate(ignoringOtherApps: true)
                visible.makeKeyAndOrderFront(nil)
                return true
            }
            return false
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        target.deminiaturize(nil)
        NSApp.activate(ignoringOtherApps: true)
        target.makeKeyAndOrderFront(nil)
        return true
    }

    func reconcileActivationPolicy() {
        let anyStandardOpenOrMinimized = managedWindows.allObjects.contains { win in
            !(win is NSPanel) && (win.isVisible || win.isMiniaturized)
        }
        let desired: NSApplication.ActivationPolicy = anyStandardOpenOrMinimized ? .regular : .accessory
        if NSApp.activationPolicy() != desired {
            NSApp.setActivationPolicy(desired)
        }
    }

    @objc nonisolated private func handleWindowLifecycle(_ notification: Notification) {
        MainActor.assumeIsolated {
            let coordinator = AppVisibilityCoordinator.shared
            if notification.name == NSWindow.willCloseNotification,
               let closingWindow = notification.object as? NSWindow {
                coordinator.unregister(closingWindow)
            }
            guard !coordinator.presentationInFlight else { return }
            coordinator.reconcileActivationPolicy()
        }
    }
}
