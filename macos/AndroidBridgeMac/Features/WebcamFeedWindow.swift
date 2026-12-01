import AppKit
import AVFoundation
import Foundation

/// Borderless floating 1280x720 black window titled "AndroidBridge Webcam Feed"
/// designed for OBS Window Capture → OBS Virtual Camera (Prompt 14).
///
/// Features:
/// - Full-bleed `AVSampleBufferDisplayLayer` with zero margins
/// - Top-left `"● LIVE"` (red) / `"PAUSED"` (yellow) badge
/// - Auto-hiding semi-transparent bottom control strip (hides after 3s of no mouse movement)
/// - 0.2s animated aspect-ratio resize on phone rotation
@MainActor
final class WebcamFeedWindow: NSObject {

    static let shared = WebcamFeedWindow()

    private var window: NSWindow?
    private var rootView: FeedContainerView?
    private let displayLayer = AVSampleBufferDisplayLayer()

    private let statusBadge = NSTextField(labelWithString: " ● LIVE ")
    private let controlStrip = NSView()
    private let cameraSegment = NSSegmentedControl()
    private let qualitySegment = NSSegmentedControl(labels: ["⚡", "HD", "FHD"], trackingMode: .selectOne, target: nil, action: nil)
    private let micButton = NSButton(title: "🎤", target: nil, action: nil)
    private let torchButton = NSButton(title: "🔦", target: nil, action: nil)
    private let zoomSlider = NSSlider(value: 1.0, minValue: 1.0, maxValue: 5.0, target: nil, action: nil)
    private let zoomLabel = NSTextField(labelWithString: "1.0x")
    private let stopButton = NSButton(title: "✕ Stop", target: nil, action: nil)
    private let infoButton = NSButton(title: "i", target: nil, action: nil)

    private var hideTimer: Timer?
    private var zoomDebounceTimer: Timer?
    private var micActive = true
    private var torchActive = false
    private var currentRotationDegrees = 0

    private override init() {
        super.init()
    }

    var isVisible: Bool {
        window?.isVisible ?? false
    }

    func show() {
        if window == nil {
            buildWindow()
        }
        WebcamReceiver.shared.feedLayer = displayLayer
        syncFromReceiver()
        if let win = window {
            AppVisibilityCoordinator.shared.present(
                win,
                autosaveName: "AndroidBridgeWebcamFeedWindow",
                minSize: NSSize(width: 480, height: 300)
            )
        }
        showControlsTemporarily()

        if !WebcamReceiver.shared.isStreaming {
            WebcamReceiver.shared.startWebcam()
        }
    }

    func closeWindow() {
        hideTimer?.invalidate()
        hideTimer = nil
        window?.orderOut(nil)
    }

    func applyRotation(degrees: Int) {
        currentRotationDegrees = degrees
        let radians = -CGFloat(degrees) * .pi / 180.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.transform = CATransform3DMakeRotation(radians, 0, 0, 1)
        if let bounds = rootView?.bounds {
            displayLayer.frame = bounds
        }
        CATransaction.commit()

        guard let win = window else { return }
        let isPortrait = (abs(degrees) % 180) == 90
        let targetSize = isPortrait ? NSSize(width: 720, height: 1280) : NSSize(width: 1280, height: 720)
        // Clamp to visible screen bounds while preserving aspect ratio
        let maxRect = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = min(1.0, min((maxRect.width - 40) / targetSize.width, (maxRect.height - 40) / targetSize.height))
        let scaledSize = NSSize(width: floor(targetSize.width * scale), height: floor(targetSize.height * scale))
        let oldFrame = win.frame
        let newOrigin = NSPoint(
            x: oldFrame.midX - scaledSize.width / 2.0,
            y: oldFrame.midY - scaledSize.height / 2.0
        )
        let targetFrame = NSRect(origin: newOrigin, size: scaledSize)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            win.animator().setFrame(targetFrame, display: true)
        }
    }

    func syncFromReceiver() {
        let rx = WebcamReceiver.shared

        if rx.isPaused {
            statusBadge.stringValue = " PAUSED "
            statusBadge.textColor = .black
            statusBadge.layer?.backgroundColor = NSColor.systemYellow.cgColor
            statusBadge.isHidden = false
        } else if rx.isStreaming {
            statusBadge.stringValue = " ● LIVE "
            statusBadge.textColor = .white
            statusBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
            statusBadge.isHidden = false
        } else {
            statusBadge.isHidden = true
        }

        let cams = rx.cameras
        if !cams.isEmpty {
            cameraSegment.segmentCount = cams.count
            for (idx, cam) in cams.enumerated() {
                cameraSegment.setLabel(cam.shortLabel, forSegment: idx)
            }
            if let selIdx = cams.firstIndex(where: { $0.id == rx.selectedCameraID }) {
                cameraSegment.selectedSegment = selIdx
            }
            let currentCam = cams.first(where: { $0.id == rx.selectedCameraID })
            let isRear = currentCam?.facing != "front"
            torchButton.isEnabled = isRear && rx.isStreaming
            if !isRear { torchActive = false }
        } else {
            cameraSegment.segmentCount = 2
            cameraSegment.setLabel("Front", forSegment: 0)
            cameraSegment.setLabel("Rear", forSegment: 1)
            torchButton.isEnabled = rx.isStreaming
        }

        cameraSegment.isEnabled = rx.isStreaming
        qualitySegment.isEnabled = rx.isStreaming
        micButton.isEnabled = rx.isStreaming
        zoomSlider.isEnabled = rx.isStreaming
        torchButton.contentTintColor = torchActive ? .systemYellow : .white
        micButton.contentTintColor = micActive ? .systemGreen : .systemOrange
    }

    // ------------------------------------------------------------- window build

    private func buildWindow() {
        let screenRect = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = min(CGFloat(1280), screenRect.width - 40)
        let h = min(CGFloat(720), screenRect.height - 40)
        let initialRect = NSRect(x: 0, y: 0, width: w, height: h)

        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "AndroidBridge Webcam Feed"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.appearance = NSAppearance(named: .darkAqua)
        win.level = .normal
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = true
        win.isMovableByWindowBackground = true
        win.collectionBehavior = [.fullScreenPrimary]
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 480, height: 300)
        win.center()
        AppVisibilityCoordinator.shared.register(
            win,
            autosaveName: "AndroidBridgeWebcamFeedWindow",
            minSize: NSSize(width: 480, height: 300)
        )

        let container = FeedContainerView(frame: NSRect(origin: .zero, size: initialRect.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        container.onMouseMoved = { [weak self] in
            self?.showControlsTemporarily()
        }
        container.onLayout = { [weak self] bounds in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.displayLayer.frame = bounds
            CATransaction.commit()
        }

        displayLayer.frame = container.bounds
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        container.layer?.addSublayer(displayLayer)

        // Top-left LIVE / PAUSED badge
        statusBadge.font = .systemFont(ofSize: 12, weight: .bold)
        statusBadge.textColor = .white
        statusBadge.wantsLayer = true
        statusBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
        statusBadge.layer?.cornerRadius = 5
        statusBadge.layer?.masksToBounds = true
        statusBadge.isHidden = true
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(statusBadge)

        // Semi-transparent bottom control strip
        controlStrip.wantsLayer = true
        controlStrip.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.78).cgColor
        controlStrip.layer?.cornerRadius = 10
        controlStrip.layer?.masksToBounds = true
        controlStrip.translatesAutoresizingMaskIntoConstraints = false

        cameraSegment.trackingMode = .selectOne
        cameraSegment.segmentStyle = .rounded
        cameraSegment.target = self
        cameraSegment.action = #selector(cameraChanged)

        qualitySegment.segmentStyle = .rounded
        qualitySegment.target = self
        qualitySegment.action = #selector(qualityChanged)
        let savedQuality = UserDefaults.standard.string(forKey: "webcam_quality") ?? "hd"
        qualitySegment.selectedSegment = savedQuality == "performance" ? 0 : (savedQuality == "fhd" ? 2 : 1)

        micButton.bezelStyle = .rounded
        micButton.target = self
        micButton.action = #selector(micTapped)
        micButton.toolTip = "Toggle Microphone"

        torchButton.bezelStyle = .rounded
        torchButton.target = self
        torchButton.action = #selector(torchTapped)
        torchButton.toolTip = "Toggle Torch (Rear camera only)"

        zoomSlider.isContinuous = true
        zoomSlider.target = self
        zoomSlider.action = #selector(zoomChanged)
        zoomSlider.widthAnchor.constraint(equalToConstant: 110).isActive = true

        zoomLabel.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        zoomLabel.textColor = .white

        stopButton.bezelStyle = .rounded
        stopButton.contentTintColor = .white
        stopButton.wantsLayer = true
        stopButton.layer?.backgroundColor = NSColor(srgbRed: 0.78, green: 0.16, blue: 0.16, alpha: 1).cgColor
        stopButton.layer?.cornerRadius = 6
        stopButton.font = .systemFont(ofSize: 12, weight: .bold)
        stopButton.target = self
        stopButton.action = #selector(stopTapped)

        infoButton.bezelStyle = .circular
        infoButton.font = .systemFont(ofSize: 11, weight: .bold)
        infoButton.toolTip = "Capture this window in OBS → Start Virtual Camera → Select 'OBS Virtual Camera' in WhatsApp/Photo Booth"
        infoButton.target = self
        infoButton.action = #selector(infoTapped)

        let stack = NSStackView(views: [
            cameraSegment,
            qualitySegment,
            micButton,
            torchButton,
            zoomSlider,
            zoomLabel,
            stopButton,
            infoButton,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        controlStrip.addSubview(stack)
        container.addSubview(controlStrip)

        NSLayoutConstraint.activate([
            statusBadge.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 78),
            statusBadge.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),

            stack.leadingAnchor.constraint(equalTo: controlStrip.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: controlStrip.trailingAnchor),
            stack.topAnchor.constraint(equalTo: controlStrip.topAnchor),
            stack.bottomAnchor.constraint(equalTo: controlStrip.bottomAnchor),

            controlStrip.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            controlStrip.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
        ])

        win.contentView = container
        rootView = container
        window = win
    }

    private func showControlsTemporarily() {
        hideTimer?.invalidate()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            controlStrip.animator().alphaValue = 1.0
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    self.controlStrip.animator().alphaValue = 0.0
                }
            }
        }
    }

    // ------------------------------------------------------------- actions

    @objc private func cameraChanged() {
        let idx = cameraSegment.selectedSegment
        let cams = WebcamReceiver.shared.cameras
        guard idx >= 0, idx < cams.count else { return }
        torchActive = false
        WebcamReceiver.shared.selectCamera(id: cams[idx].id)
        syncFromReceiver()
        showControlsTemporarily()
    }

    @objc private func qualityChanged() {
        let mode: String
        switch qualitySegment.selectedSegment {
        case 0: mode = "performance"
        case 2: mode = "fhd"
        default: mode = "hd"
        }
        WebcamReceiver.shared.setQuality(mode: mode)
        showControlsTemporarily()
    }

    @objc private func micTapped() {
        micActive.toggle()
        micButton.title = micActive ? "🎤" : "🔇"
        WebcamReceiver.shared.setMic(enabled: micActive)
        syncFromReceiver()
        showControlsTemporarily()
    }

    @objc private func torchTapped() {
        torchActive.toggle()
        WebcamReceiver.shared.setTorch(enabled: torchActive)
        syncFromReceiver()
        showControlsTemporarily()
    }

    @objc private func zoomChanged() {
        let val = zoomSlider.doubleValue
        zoomLabel.stringValue = String(format: "%.1fx", val)
        showControlsTemporarily()
        zoomDebounceTimer?.invalidate()
        zoomDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
            Task { @MainActor in
                WebcamReceiver.shared.setZoom(level: val)
            }
        }
    }

    @objc private func stopTapped() {
        WebcamReceiver.shared.stopWebcam()
        closeWindow()
    }

    @objc private func infoTapped() {
        let alert = NSAlert()
        alert.messageText = "Use with OBS Virtual Camera"
        alert.informativeText =
            "1. Keep this 'AndroidBridge Webcam Feed' window open\n" +
            "2. In OBS: Add Source → Window Capture → select 'AndroidBridge Webcam Feed'\n" +
            "3. Click 'Start Virtual Camera' in OBS\n" +
            "4. In WhatsApp, Photo Booth, or Zoom, select 'OBS Virtual Camera'"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

/// Tracks mouse movement and layout changes for `WebcamFeedWindow`.
private final class FeedContainerView: NSView {
    var onMouseMoved: (() -> Void)?
    var onLayout: ((CGRect) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onMouseMoved?()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onMouseMoved?()
    }

    override func layout() {
        super.layout()
        onLayout?(bounds)
    }
}
