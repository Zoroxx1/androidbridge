import AppKit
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

    func body(content: Content) -> some View {
        let highContrast = reduceTransparency || contrast == .increased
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
        if !reduceTransparency && contrast != .increased, #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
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

    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(nsColor: .windowBackgroundColor))
        } else if #available(macOS 26.0, *) {
            // macOS 26+ windows host SwiftUI content inside a single `NSGlassEffectView` root
            // (and `NSPopover` supplies its own shell) — never stack `NSVisualEffectView` behind glass.
            // Subtle light-body tint ensures luminous refraction even over neutral wallpapers.
            content.background(Color.white.opacity(0.035))
        } else {
            content.background(
                ZStack {
                    LiquidGlassWindowVisualEffect()
                        .ignoresSafeArea()
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.05),
                            Color.accentColor.opacity(0.03),
                            Color.clear,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .ignoresSafeArea()
                }
            )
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
        borderTint: Color? = nil
    ) -> some View {
        modifier(ABSurfaceCardModifier(cornerRadius: cornerRadius, tint: tint, borderTint: borderTint))
    }

    func abHoverLift(scale: CGFloat = 1.02) -> some View {
        modifier(ABHoverLiftModifier(hoverScale: scale))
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
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    enum Radius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 10
        static let card: CGFloat = 14
        static let window: CGFloat = 16
        static let bubble: CGFloat = 16
    }
}

struct ABSurfaceCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    let borderTint: Color?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let highContrast = reduceTransparency || contrast == .increased
        let baseColor: Color = highContrast
            ? Color(nsColor: .controlBackgroundColor)
            : Color(nsColor: .controlBackgroundColor).opacity(0.66)

        content
            .background(
                ZStack {
                    shape.fill(baseColor)
                    if let tint {
                        shape.fill(tint.opacity(highContrast ? 0.22 : 0.14))
                    }
                }
            )
            .overlay(
                shape.strokeBorder(
                    borderTint ?? (highContrast ? Color.primary.opacity(0.28) : Color.primary.opacity(0.11)),
                    lineWidth: highContrast ? 1.0 : 0.75
                )
            )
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

    /// Creates a behind-window Liquid Glass root view for AppKit `NSWindow`s:
    /// `NSGlassEffectView` on macOS 26+, `NSVisualEffectView` ONLY on macOS 15, or solid
    /// `NSColor.windowBackgroundColor` when Reduce Transparency / Increase Contrast is enabled.
    /// Never used over live video surfaces (Mirror / DeX / Webcam Feed).
    static func makeWindowBackground(frame: NSRect, contentView innerContent: NSView? = nil) -> NSView {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if reduce {
            let plain = NSView(frame: frame)
            plain.wantsLayer = true
            plain.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            plain.autoresizingMask = [.width, .height]
            if let innerContent {
                innerContent.frame = plain.bounds
                innerContent.autoresizingMask = [.width, .height]
                plain.addSubview(innerContent)
            }
            return plain
        }
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = ABDesignTokens.Radius.window
            glass.autoresizingMask = [.width, .height]
            if let innerContent {
                innerContent.frame = glass.bounds
                innerContent.autoresizingMask = [.width, .height]
                glass.contentView = innerContent
            }
            return glass
        }
        let vev = NSVisualEffectView(frame: frame)
        vev.material = .underWindowBackground
        vev.blendingMode = .behindWindow
        vev.state = .followsWindowActiveState
        vev.autoresizingMask = [.width, .height]
        if let innerContent {
            innerContent.frame = vev.bounds
            innerContent.autoresizingMask = [.width, .height]
            vev.addSubview(innerContent)
        }
        return vev
    }

    static func configureGlassWindowAppearance(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        window.appearance = nil

        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if !reduce, #available(macOS 26.0, *) {
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
        } else if reduce {
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
        }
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
    private var observedWindowNumbers = Set<Int>()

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

        let num = window.windowNumber
        if !observedWindowNumbers.contains(num) {
            observedWindowNumbers.insert(num)
            let nc = NotificationCenter.default
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.willCloseNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didMiniaturizeNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didDeminiaturizeNotification, object: window)
            nc.addObserver(self, selector: #selector(handleWindowLifecycle(_:)), name: NSWindow.didBecomeKeyNotification, object: window)
        }
    }

    private func applyWindowBehavior(to window: NSWindow, replaceStyleMask: Bool) {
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
    }

    func present(_ window: NSWindow, autosaveName: String? = nil, minSize: NSSize? = nil) {
        MenuBarManager.shared?.closePopover()
        register(window, autosaveName: autosaveName, minSize: minSize)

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

        let frontApp = NSWorkspace.shared.frontmostApplication
        let isOtherAppFrontmost = frontApp != nil && frontApp?.processIdentifier != ProcessInfo.processInfo.processIdentifier
        if !isOtherAppFrontmost && NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        DispatchQueue.main.async {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = true
            window.standardWindowButton(.zoomButton)?.isEnabled = true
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
                NSApp.activate(ignoringOtherApps: true)
                visible.makeKeyAndOrderFront(nil)
                return true
            }
            return false
        }
        if !(target is NSPanel), NSApp.activationPolicy() != .regular {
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
        Task { @MainActor in
            // 150ms debounce so `isVisible` / `isMiniaturized` settle before policy reconciliation.
            try? await Task.sleep(nanoseconds: 150_000_000)
            AppVisibilityCoordinator.shared.reconcileActivationPolicy()
        }
    }
}
