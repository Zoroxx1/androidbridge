import AppKit
import Combine
import SwiftUI

/// The status item: a circle that is green while the bridge is up and grey while it
/// searches, optionally paired with the live phone battery percentage (Stage 3),
/// opening an NSPopover with the full control surface.
@MainActor
final class MenuBarManager: NSObject, ObservableObject {

    static weak var shared: MenuBarManager?

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    func start() {
        Self.shared = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.makeIcon(connected: false)
        item.button?.imagePosition = .imageLeft
        item.button?.toolTip = "AndroidBridge"
        item.button?.action = #selector(togglePopover(_:))
        item.button?.target = self
        statusItem = item

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarView().environmentObject(self)
        )

        CallHandler.onIncomingCall = { [weak self] in
            self?.showPopoverForIncomingCall()
        }

        ConnectionManager.shared.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                Task { @MainActor in
                    if case .connected = state {
                        // keep live battery
                    } else if !TransferEngine.shared.hasActiveDevice {
                        BatteryStore.shared.clear()
                    }
                    self?.render(state)
                }
            }
            .store(in: &cancellables)

        WebcamReceiver.shared.$isStreaming
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.render(ConnectionManager.shared.state) }
            }
            .store(in: &cancellables)

        BatteryStore.shared.$level
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.render(ConnectionManager.shared.state) }
            }
            .store(in: &cancellables)

        BatteryStore.shared.$isCharging
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.render(ConnectionManager.shared.state) }
            }
            .store(in: &cancellables)

        BatteryStore.shared.$showInMenuBar
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.render(ConnectionManager.shared.state) }
            }
            .store(in: &cancellables)

        render(ConnectionManager.shared.state)
    }

    func showPopoverForIncomingCall() {
        openPopover()
    }

    func openPopover() {
        guard !popover.isShown, let button = statusItem?.button, button.window != nil else { return }
        popover.appearance = ABAppearance.shared.nsAppearance
        popover.contentViewController?.view.window?.initialFirstResponder = nil
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            let win = self.popover.contentViewController?.view.window
            win?.initialFirstResponder = nil
            win?.makeFirstResponder(nil)
            win?.makeKey()
        }
    }

    func stop() {
        cancellables.removeAll()
        if popover.isShown {
            popover.performClose(nil)
        }
        popover.close()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
    }

    /// Called by the popover's "Open Messages" button.
    func openMessages() {
        closePopover()
        SmsWindow.shared.show()
    }

    func closePopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    func refreshAppearance() {
        popover.appearance = ABAppearance.shared.nsAppearance
    }

    @objc nonisolated private func togglePopover(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let button = statusItem?.button, button.window != nil else { return }
            if popover.isShown {
                popover.performClose(nil)
            } else {
                popover.appearance = ABAppearance.shared.nsAppearance
                popover.contentViewController?.view.window?.initialFirstResponder = nil
                NSApp.activate(ignoringOtherApps: true)
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.popover.isShown else { return }
                    let win = self.popover.contentViewController?.view.window
                    win?.initialFirstResponder = nil
                    win?.makeFirstResponder(nil)
                    win?.makeKey()
                }
            }
        }
    }

    private func render(_ state: ConnectionManager.State) {
        let wifiConnected: Bool
        switch state {
        case .connected:
            wifiConnected = true
        case .idle, .searching:
            wifiConnected = false
        }
        let anyConnected = wifiConnected || TransferEngine.shared.hasActiveDevice
        guard let button = statusItem?.button else { return }
        let darkMenuBar = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        button.image = Self.makeIcon(
            connected: wifiConnected,
            webcamActive: WebcamReceiver.shared.isStreaming,
            darkMenuBar: darkMenuBar
        )

        let battery = BatteryStore.shared
        if anyConnected, battery.showInMenuBar, let text = battery.compactText {
            let color: NSColor
            if battery.isLow {
                color = .systemRed
            } else if battery.isCharging {
                color = .systemGreen
            } else {
                color = .labelColor
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: color,
                .baselineOffset: 0.5,
            ]
            button.attributedTitle = NSAttributedString(string: " \(text)", attributes: attrs)
            button.toolTip = "AndroidBridge · Phone Battery \(battery.statusDescription)"
        } else {
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.toolTip = "AndroidBridge"
        }
    }

    /// Draws a crisp phone-to-Mac link symbol with live connection dot for the menu bar.
    private static func makeIcon(connected: Bool, webcamActive: Bool = false, darkMenuBar: Bool = true) -> NSImage {
        let symbolName = connected ? "iphone.and.arrow.forward" : "iphone"
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AndroidBridge") {
            let fg: NSColor = darkMenuBar ? .white : .black
            let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [fg]))
            let configured = sym.withSymbolConfiguration(config) ?? sym
            let size = NSSize(width: max(18, configured.size.width + 6), height: 18)
            let composed = NSImage(size: size, flipped: false) { rect in
                let drawRect = NSRect(
                    x: 1,
                    y: (rect.height - configured.size.height) * 0.5,
                    width: configured.size.width,
                    height: configured.size.height
                )
                configured.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: connected ? 0.96 : 0.62)
                let dotColor: NSColor = webcamActive
                    ? .systemRed
                    : (connected ? NSColor(srgbRed: 0.08, green: 0.78, blue: 0.62, alpha: 1.0) : NSColor.systemGray)
                dotColor.setFill()
                let dotRect = NSRect(x: size.width - 5.5, y: 2.5, width: 5, height: 5)
                NSBezierPath(ovalIn: dotRect).fill()
                return true
            }
            composed.isTemplate = false
            return composed
        }
        return NSImage(size: NSSize(width: 14, height: 14))
    }
}
