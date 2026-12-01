import AppKit
import AVFoundation
import Foundation

/// 280pt-wide floating NSPanel for controlling Phone as Webcam (Prompt 14):
/// - Live 16:9 preview + LIVE/PAUSED badge
/// - OBS detection status + "Get OBS" button
/// - Always-visible 4-step OBS Virtual Camera setup guide
/// - Full-width teal "Open Feed Window" button
/// - Camera selector, quality selector, torch, mic, 200ms-debounced zoom slider
/// - Full-width red "Stop Webcam" button
@MainActor
final class WebcamControlPanel: NSObject {

    static let shared = WebcamControlPanel()

    private var panel: NSPanel?
    private let previewContainer = NSView()
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let liveBadge = NSTextField(labelWithString: " ● LIVE ")
    private let cameraSegment = NSSegmentedControl()
    private let qualitySegment = NSSegmentedControl(labels: ["⚡ Fast", "HD", "FHD"], trackingMode: .selectOne, target: nil, action: nil)
    private let torchButton = NSButton(title: "🔦 Torch", target: nil, action: nil)
    private let micButton = NSButton(title: "🎤 Mic", target: nil, action: nil)
    private let zoomSlider = NSSlider(value: 1.0, minValue: 1.0, maxValue: 5.0, target: nil, action: nil)
    private let zoomValueLabel = NSTextField(labelWithString: "1.0x")
    private let obsStatusLabel = NSTextField(labelWithString: "")
    private let getOBSButton = NSButton(title: "Get OBS", target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let howToBox = NSTextField(wrappingLabelWithString:
        "How to Use (WhatsApp / Photo Booth / Zoom):\n" +
        "1. Click \"Open Feed Window\" below\n" +
        "2. In OBS: Add Source → Window Capture → select \"AndroidBridge Webcam Feed\"\n" +
        "3. Click \"Start Virtual Camera\" in OBS\n" +
        "4. Select \"OBS Virtual Camera\" in WhatsApp, Photo Booth, or Zoom"
    )

    private var torchActive = false
    private var micActive = true
    private var zoomDebounceTimer: Timer?

    private override init() {
        super.init()
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        WebcamReceiver.shared.previewLayer = displayLayer
        syncFromReceiver()
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)

        if !WebcamReceiver.shared.isStreaming {
            WebcamReceiver.shared.startWebcam()
        }
    }

    func applyPreviewRotation(degrees: Int) {
        let radians = -CGFloat(degrees) * .pi / 180.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.transform = CATransform3DMakeRotation(radians, 0, 0, 1)
        displayLayer.frame = previewContainer.bounds
        CATransaction.commit()
    }

    func syncFromReceiver() {
        let rx = WebcamReceiver.shared

        if rx.isPaused {
            liveBadge.stringValue = " PAUSED "
            liveBadge.textColor = .black
            liveBadge.layer?.backgroundColor = NSColor.systemYellow.cgColor
            liveBadge.isHidden = false
        } else if rx.isStreaming {
            liveBadge.stringValue = " ● LIVE "
            liveBadge.textColor = .white
            liveBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
            liveBadge.isHidden = false
        } else {
            liveBadge.isHidden = true
        }

        // Camera selector segments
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
        updateTorchTint()

        // OBS Virtual Camera status check
        if rx.isOBSInstalled {
            obsStatusLabel.stringValue = "✓ OBS detected — Virtual Camera ready"
            obsStatusLabel.textColor = .systemGreen
            getOBSButton.isHidden = true
        } else {
            obsStatusLabel.stringValue = "⚠ Install OBS for WhatsApp/Photo Booth support"
            obsStatusLabel.textColor = .systemOrange
            getOBSButton.isHidden = false
        }

        errorLabel.stringValue = rx.errorBanner
        errorLabel.isHidden = rx.errorBanner.isEmpty
    }

    private func buildPanel() {
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 615),
            styleMask: [.titled, .closable, .miniaturizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.title = "AndroidBridge Webcam"
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.center()

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 12, right: 10)
        root.translatesAutoresizingMaskIntoConstraints = false

        // TOP: 260x146 16:9 preview + LIVE/PAUSED badge
        previewContainer.wantsLayer = true
        previewContainer.layer?.backgroundColor = NSColor.black.cgColor
        previewContainer.layer?.cornerRadius = 8
        previewContainer.layer?.masksToBounds = true
        previewContainer.translatesAutoresizingMaskIntoConstraints = false

        displayLayer.frame = NSRect(x: 0, y: 0, width: 260, height: 146)
        displayLayer.videoGravity = .resizeAspectFill
        previewContainer.layer?.addSublayer(displayLayer)

        liveBadge.font = .systemFont(ofSize: 10, weight: .bold)
        liveBadge.textColor = .white
        liveBadge.wantsLayer = true
        liveBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
        liveBadge.layer?.cornerRadius = 4
        liveBadge.layer?.masksToBounds = true
        liveBadge.isHidden = true
        liveBadge.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(liveBadge)

        NSLayoutConstraint.activate([
            previewContainer.widthAnchor.constraint(equalToConstant: 260),
            previewContainer.heightAnchor.constraint(equalToConstant: 146),
            liveBadge.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 8),
            liveBadge.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 8),
        ])
        root.addArrangedSubview(previewContainer)

        // OPEN FEED WINDOW BUTTON (Full-width teal)
        let openFeedBtn = NSButton(title: "Open Feed Window", target: self, action: #selector(openFeedTapped))
        openFeedBtn.bezelStyle = .rounded
        openFeedBtn.contentTintColor = .white
        openFeedBtn.wantsLayer = true
        openFeedBtn.layer?.backgroundColor = NSColor(srgbRed: 0.0, green: 0.537, blue: 0.482, alpha: 1).cgColor
        openFeedBtn.layer?.cornerRadius = 8
        openFeedBtn.font = .systemFont(ofSize: 13, weight: .bold)
        root.addArrangedSubview(openFeedBtn)
        openFeedBtn.widthAnchor.constraint(equalToConstant: 260).isActive = true
        openFeedBtn.heightAnchor.constraint(equalToConstant: 34).isActive = true

        // CAMERA SELECTOR
        cameraSegment.trackingMode = .selectOne
        cameraSegment.target = self
        cameraSegment.action = #selector(cameraChanged)
        cameraSegment.segmentStyle = .rounded
        root.addArrangedSubview(cameraSegment)
        cameraSegment.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // QUALITY SELECTOR
        qualitySegment.target = self
        qualitySegment.action = #selector(qualityChanged)
        qualitySegment.segmentStyle = .rounded
        let savedQuality = UserDefaults.standard.string(forKey: "webcam_quality") ?? "hd"
        qualitySegment.selectedSegment = savedQuality == "performance" ? 0 : (savedQuality == "fhd" ? 2 : 1)
        root.addArrangedSubview(qualitySegment)
        qualitySegment.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // CONTROLS ROW (Torch, Mic)
        torchButton.bezelStyle = .rounded
        torchButton.target = self
        torchButton.action = #selector(torchTapped)

        micButton.bezelStyle = .rounded
        micButton.target = self
        micButton.action = #selector(micTapped)
        micButton.contentTintColor = .systemGreen

        let toggleRow = NSStackView(views: [torchButton, micButton])
        toggleRow.orientation = .horizontal
        toggleRow.spacing = 8
        toggleRow.distribution = .fillEqually
        root.addArrangedSubview(toggleRow)
        toggleRow.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // ZOOM SLIDER
        zoomSlider.isContinuous = true
        zoomSlider.target = self
        zoomSlider.action = #selector(zoomChanged)
        zoomValueLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        zoomValueLabel.textColor = .secondaryLabelColor
        let zoomRow = NSStackView(views: [NSTextField(labelWithString: "Zoom"), zoomSlider, zoomValueLabel])
        zoomRow.orientation = .horizontal
        zoomRow.spacing = 6
        root.addArrangedSubview(zoomRow)
        zoomRow.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // OBS STATUS LINE + GET OBS BUTTON
        obsStatusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        obsStatusLabel.lineBreakMode = .byWordWrapping
        obsStatusLabel.maximumNumberOfLines = 2
        getOBSButton.bezelStyle = .rounded
        getOBSButton.controlSize = .small
        getOBSButton.target = self
        getOBSButton.action = #selector(getOBSTapped)
        let obsRow = NSStackView(views: [obsStatusLabel, getOBSButton])
        obsRow.orientation = .horizontal
        obsRow.spacing = 6
        root.addArrangedSubview(obsRow)
        obsRow.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // ERROR BANNER
        errorLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        errorLabel.textColor = .systemOrange
        errorLabel.isHidden = true
        root.addArrangedSubview(errorLabel)
        errorLabel.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // ALWAYS-VISIBLE 4-STEP HOW TO USE GUIDE
        howToBox.font = .systemFont(ofSize: 10.5)
        howToBox.textColor = .secondaryLabelColor
        root.addArrangedSubview(howToBox)
        howToBox.widthAnchor.constraint(equalToConstant: 260).isActive = true

        // STOP WEBCAM BUTTON (Full-width red)
        let stopBtn = NSButton(title: "Stop Webcam", target: self, action: #selector(stopTapped))
        stopBtn.bezelStyle = .rounded
        stopBtn.contentTintColor = .white
        stopBtn.wantsLayer = true
        stopBtn.layer?.backgroundColor = NSColor(srgbRed: 0.78, green: 0.16, blue: 0.16, alpha: 1).cgColor
        stopBtn.layer?.cornerRadius = 8
        stopBtn.font = .systemFont(ofSize: 13, weight: .bold)
        root.addArrangedSubview(stopBtn)
        stopBtn.widthAnchor.constraint(equalToConstant: 260).isActive = true
        stopBtn.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 615))
        container.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: container.topAnchor),
            root.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        p.contentView = container
        panel = p
    }

    private func updateTorchTint() {
        torchButton.contentTintColor = torchActive ? .systemYellow : nil
    }

    @objc private func openFeedTapped() {
        WebcamFeedWindow.shared.show()
    }

    @objc private func cameraChanged() {
        let idx = cameraSegment.selectedSegment
        let cams = WebcamReceiver.shared.cameras
        guard idx >= 0, idx < cams.count else { return }
        torchActive = false
        updateTorchTint()
        WebcamReceiver.shared.selectCamera(id: cams[idx].id)
        syncFromReceiver()
        WebcamFeedWindow.shared.syncFromReceiver()
    }

    @objc private func qualityChanged() {
        let mode: String
        switch qualitySegment.selectedSegment {
        case 0: mode = "performance"
        case 2: mode = "fhd"
        default: mode = "hd"
        }
        WebcamReceiver.shared.setQuality(mode: mode)
    }

    @objc private func torchTapped() {
        torchActive.toggle()
        updateTorchTint()
        WebcamReceiver.shared.setTorch(enabled: torchActive)
    }

    @objc private func micTapped() {
        micActive.toggle()
        micButton.title = micActive ? "🎤 Mic" : "🔇 Muted"
        micButton.contentTintColor = micActive ? .systemGreen : .systemOrange
        WebcamReceiver.shared.setMic(enabled: micActive)
    }

    @objc private func zoomChanged() {
        let val = zoomSlider.doubleValue
        zoomValueLabel.stringValue = String(format: "%.1fx", val)
        zoomDebounceTimer?.invalidate()
        zoomDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
            Task { @MainActor in
                WebcamReceiver.shared.setZoom(level: val)
            }
        }
    }

    @objc private func getOBSTapped() {
        if let url = URL(string: "https://obsproject.com") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func stopTapped() {
        WebcamReceiver.shared.stopWebcam()
        WebcamFeedWindow.shared.closeWindow()
        panel?.orderOut(nil)
    }
}
