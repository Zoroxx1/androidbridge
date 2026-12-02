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
        guard !popover.isShown, let button = statusItem?.button, button.window != nil else { return }
        button.performClick(nil)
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

    @objc nonisolated private func togglePopover(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let button = statusItem?.button, button.window != nil else { return }
            if popover.isShown {
                popover.performClose(nil)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.popover.isShown else { return }
                    self.popover.contentViewController?.view.window?.makeKey()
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
        button.image = Self.makeIcon(connected: wifiConnected, webcamActive: WebcamReceiver.shared.isStreaming)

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

    /// Draws the circle in code so the icon needs no asset catalog.
    private static func makeIcon(connected: Bool, webcamActive: Bool = false) -> NSImage {
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            let inset = rect.insetBy(dx: 2, dy: 2)
            let color: NSColor = connected
                ? NSColor(srgbRed: 0.04, green: 0.48, blue: 0.25, alpha: 1)
                : NSColor(srgbRed: 0.55, green: 0.52, blue: 0.47, alpha: 1)
            color.setFill()
            NSBezierPath(ovalIn: inset).fill()

            if !connected {
                NSColor.white.withAlphaComponent(0.9).setStroke()
                let ring = NSBezierPath(ovalIn: inset.insetBy(dx: 3.5, dy: 3.5))
                ring.lineWidth = 1.4
                ring.stroke()
            }
            if webcamActive {
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width - 5.5, y: size.height - 5.5, width: 5, height: 5)).fill()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
