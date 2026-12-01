import AppKit
import Combine
import SwiftUI

/// The status item: a circle that is green while the bridge is up and grey while it
/// searches, opening an NSPopover (not a window) with the full control surface.
///
/// The dot is driven by Combine on `ConnectionManager.shared.state`, so opening the
/// popover can never replace this subscription — `MenuBarView` observes the same
/// published state instead of installing its own callback.
@MainActor
final class MenuBarManager: NSObject, ObservableObject {

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables = Set<AnyCancellable>()

    func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.makeIcon(connected: false)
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
                Task { @MainActor in self?.render(state) }
            }
            .store(in: &cancellables)

        WebcamReceiver.shared.$isStreaming
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.render(ConnectionManager.shared.state) }
            }
            .store(in: &cancellables)

        render(ConnectionManager.shared.state)
    }

    func showPopoverForIncomingCall() {
        if !popover.isShown {
            statusItem?.button?.performClick(nil)
        }
    }

    func stop() {
        cancellables.removeAll()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        statusItem = nil
        popover.close()
    }

    /// Called by the popover's "Open Messages" button.
    func openMessages() {
        SmsWindow.shared.show()
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// Green = connected, grey = searching. No other states, no badges, no dialogs.
    private func render(_ state: ConnectionManager.State) {
        let connected: Bool
        switch state {
        case .connected:
            connected = true
        case .idle, .searching:
            connected = false
        }
        statusItem?.button?.image = Self.makeIcon(connected: connected, webcamActive: WebcamReceiver.shared.isStreaming)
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

            // A hollow ring when searching reads as "still looking" at a glance.
            if !connected {
                NSColor.white.withAlphaComponent(0.9).setStroke()
                let ring = NSBezierPath(ovalIn: inset.insetBy(dx: 3.5, dy: 3.5))
                ring.lineWidth = 1.4
                ring.stroke()
            }
            if webcamActive {
                // Green camera badge dot in top-right corner when Phone as Webcam is active.
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: size.width - 5.5, y: size.height - 5.5, width: 5, height: 5)).fill()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
