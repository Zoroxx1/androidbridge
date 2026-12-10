import AppKit
import AVFoundation
import Foundation

/// Host view keeping `AVSampleBufferDisplayLayer` 100% crisp on a pure black backing layer
/// (zero blur or Liquid Glass over video!) while resizing fluidly with the window.
private final class WebcamPreviewHostView: NSView {
    let videoLayer: AVSampleBufferDisplayLayer
    var rotationDegrees: Int = 0

    init(videoLayer: AVSampleBufferDisplayLayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        videoLayer.videoGravity = .resizeAspect
        layer?.addSublayer(videoLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let radians = -CGFloat(rotationDegrees) * .pi / 180.0
        videoLayer.transform = CATransform3DMakeRotation(radians, 0, 0, 1)
        videoLayer.frame = bounds
        CATransaction.commit()
    }
}

/// Standard resizable / minimizable / fullscreen `NSWindow` for Phone as Webcam:
/// - Crisp, unblurred 16:9+ live preview (`AVSampleBufferDisplayLayer` on pure black)
/// - Liquid Glass controls card underneath (Camera, Quality, Torch, Mic, Zoom, OBS status, Open Feed, Stop)
@MainActor
final class WebcamControlPanel: NSObject {

    static let shared = WebcamControlPanel()

    private var panel: NSWindow?
    private lazy var previewContainer = WebcamPreviewHostView(videoLayer: displayLayer)
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let liveBadge = NSTextField(labelWithString: " ● LIVE ")
    private let cameraSegment = NSSegmentedControl()
    private let qualitySegment: NSSegmentedControl = {
        let fastImg = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Fast")
        let s = NSSegmentedControl(labels: ["Fast", "HD", "FHD"], trackingMode: .selectOne, target: nil, action: nil)
        if let fastImg {
            s.setImage(fastImg, forSegment: 0)
        }
        return s
    }()
    private let torchButton: NSButton = {
        let b = NSButton(title: "Torch", target: nil, action: nil)
        b.image = NSImage(systemSymbolName: "flashlight.off.fill", accessibilityDescription: "Torch")
        b.imagePosition = .imageLeading
        b.isBordered = false
        b.focusRingType = .none
        return b
    }()
    private let micButton: NSButton = {
        let b = NSButton(title: "Mic", target: nil, action: nil)
        b.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Mic")
        b.imagePosition = .imageLeading
        b.isBordered = false
        b.focusRingType = .none
        return b
    }()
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
    private weak var controlsCardView: NSView?
    private var pillHolders: [NSView] = []

    private override init() {
        super.init()
    }

    func show() {
        if panel == nil {
            buildPanel()
        }
        WebcamReceiver.shared.previewLayer = displayLayer
        syncFromReceiver()
        if let win = panel {
            ABWindowRegistry.shared.add(win)
            ABAppearance.shared.apply(to: win)
            AppVisibilityCoordinator.shared.presentWindow(win)
        }

        if !WebcamReceiver.shared.isStreaming {
            WebcamReceiver.shared.startWebcam()
        }
    }

    func applyPreviewRotation(degrees: Int) {
        previewContainer.rotationDegrees = degrees
        previewContainer.needsLayout = true
        previewContainer.layoutSubtreeIfNeeded()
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
        let initialRect = NSRect(x: 0, y: 0, width: 420, height: 640)
        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "AndroidBridge Webcam"

        let contentHost = NSView(frame: initialRect)
        contentHost.autoresizingMask = [.width, .height]

        let titleLabel = NSTextField(labelWithString: "Phone Webcam")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(titleLabel)

        // 1. Crisp, unblurred black video preview container (expands flexibly on resize/fullscreen)
        previewContainer.translatesAutoresizingMaskIntoConstraints = false

        liveBadge.font = .systemFont(ofSize: 10, weight: .bold)
        liveBadge.textColor = .white
        liveBadge.wantsLayer = true
        liveBadge.layer?.backgroundColor = NSColor.systemRed.cgColor
        liveBadge.layer?.cornerRadius = 5
        liveBadge.layer?.masksToBounds = true
        liveBadge.isHidden = true
        liveBadge.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(liveBadge)

        // 2. Controls stack inside a Liquid Glass card (strictly below video, never overlapping video)
        let controlsInner = NSView(frame: .zero)
        let controlsStack = NSStackView()
        controlsStack.orientation = .vertical
        controlsStack.alignment = .leading
        controlsStack.spacing = 10
        controlsStack.translatesAutoresizingMaskIntoConstraints = false

        let openFeedPill = makeSingleLayerActionButton(
            title: "Open Feed Window",
            symbol: "rectangle.inset.filled.on.rectangle",
            fillColor: NSColor(srgbRed: 0.0, green: 0.537, blue: 0.482, alpha: 0.85),
            action: #selector(openFeedTapped)
        )
        controlsStack.addArrangedSubview(openFeedPill)

        cameraSegment.trackingMode = .selectOne
        cameraSegment.target = self
        cameraSegment.action = #selector(cameraChanged)
        cameraSegment.segmentStyle = .rounded
        cameraSegment.segmentDistribution = .fillEqually
        cameraSegment.focusRingType = .none
        controlsStack.addArrangedSubview(cameraSegment)

        qualitySegment.target = self
        qualitySegment.action = #selector(qualityChanged)
        qualitySegment.segmentStyle = .rounded
        qualitySegment.segmentDistribution = .fillEqually
        qualitySegment.focusRingType = .none
        let savedQuality = UserDefaults.standard.string(forKey: "webcam_quality") ?? "hd"
        qualitySegment.selectedSegment = savedQuality == "performance" ? 0 : (savedQuality == "fhd" ? 2 : 1)
        controlsStack.addArrangedSubview(qualitySegment)

        torchButton.target = self
        torchButton.action = #selector(torchTapped)
        torchButton.font = .systemFont(ofSize: 12.5, weight: .semibold)
        torchButton.contentTintColor = .labelColor
        let torchWrap = wrapControlPill(torchButton)

        micButton.target = self
        micButton.action = #selector(micTapped)
        micButton.font = .systemFont(ofSize: 12.5, weight: .semibold)
        micButton.contentTintColor = .systemGreen
        let micWrap = wrapControlPill(micButton)

        let toggleRow = NSStackView(views: [torchWrap, micWrap])
        toggleRow.orientation = .horizontal
        toggleRow.alignment = .centerY
        toggleRow.spacing = 8
        toggleRow.distribution = .fillEqually
        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.addArrangedSubview(toggleRow)

        zoomSlider.isContinuous = true
        zoomSlider.target = self
        zoomSlider.action = #selector(zoomChanged)
        zoomValueLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        zoomValueLabel.textColor = .secondaryLabelColor
        let zoomTitle = NSTextField(labelWithString: "Zoom")
        zoomTitle.font = .systemFont(ofSize: 12, weight: .medium)
        let zoomRow = NSStackView(views: [zoomTitle, zoomSlider, zoomValueLabel])
        zoomRow.orientation = .horizontal
        zoomRow.spacing = 8
        zoomRow.translatesAutoresizingMaskIntoConstraints = false
        controlsStack.addArrangedSubview(zoomRow)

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
        controlsStack.addArrangedSubview(obsRow)

        errorLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        errorLabel.textColor = .systemOrange
        errorLabel.isHidden = true
        controlsStack.addArrangedSubview(errorLabel)

        howToBox.font = .systemFont(ofSize: 11)
        howToBox.textColor = .secondaryLabelColor
        controlsStack.addArrangedSubview(howToBox)

        let stopPill = makeSingleLayerActionButton(
            title: "Stop Webcam",
            symbol: "stop.circle.fill",
            fillColor: NSColor(srgbRed: 0.78, green: 0.16, blue: 0.16, alpha: 0.85),
            action: #selector(stopTapped)
        )
        controlsStack.addArrangedSubview(stopPill)

        controlsInner.addSubview(controlsStack)
        controlsInner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            controlsStack.topAnchor.constraint(equalTo: controlsInner.topAnchor, constant: 14),
            controlsStack.leadingAnchor.constraint(equalTo: controlsInner.leadingAnchor, constant: 14),
            controlsStack.trailingAnchor.constraint(equalTo: controlsInner.trailingAnchor, constant: -14),
            controlsStack.bottomAnchor.constraint(equalTo: controlsInner.bottomAnchor, constant: -14),

            openFeedPill.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            cameraSegment.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            qualitySegment.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            toggleRow.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            toggleRow.heightAnchor.constraint(equalToConstant: 32),
            zoomRow.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            obsRow.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
            stopPill.widthAnchor.constraint(equalTo: controlsStack.widthAnchor),
        ])

        let glassControlsCard = NSView()
        self.controlsCardView = glassControlsCard
        glassControlsCard.wantsLayer = true
        glassControlsCard.layer?.backgroundColor = NSColor.white.withAlphaComponent(CGFloat(ABSurface.card(ABAppearance.shared.effectiveTransparency))).cgColor
        glassControlsCard.layer?.cornerRadius = ABRadius.card
        glassControlsCard.layer?.borderWidth = 0.75
        glassControlsCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        glassControlsCard.translatesAutoresizingMaskIntoConstraints = false
        glassControlsCard.addSubview(controlsInner)
        NSLayoutConstraint.activate([
            controlsInner.topAnchor.constraint(equalTo: glassControlsCard.topAnchor),
            controlsInner.leadingAnchor.constraint(equalTo: glassControlsCard.leadingAnchor),
            controlsInner.trailingAnchor.constraint(equalTo: glassControlsCard.trailingAnchor),
            controlsInner.bottomAnchor.constraint(equalTo: glassControlsCard.bottomAnchor),
        ])

        contentHost.addSubview(previewContainer)
        contentHost.addSubview(glassControlsCard)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 10),
            titleLabel.centerXAnchor.constraint(equalTo: contentHost.centerXAnchor),

            liveBadge.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 10),
            liveBadge.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 10),

            previewContainer.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 36),
            previewContainer.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 14),
            previewContainer.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -14),
            previewContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),

            glassControlsCard.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 12),
            glassControlsCard.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 14),
            glassControlsCard.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -14),
            glassControlsCard.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -14),
        ])

        LiquidGlassAppKit.applyGlassWindowRoot(to: win, contentView: contentHost)
        AppVisibilityCoordinator.shared.configureStandardWindow(
            win,
            autosaveName: "AndroidBridgeWebcamControlWindow",
            minSize: NSSize(width: 360, height: 560),
            initialSize: initialRect.size
        )
        ABWindowRegistry.shared.add(win) { [weak self] in
            self?.applySurfaceColors()
        }
        panel = win
    }

    private func applySurfaceColors() {
        let alpha = CGFloat(ABAppearance.shared.effectiveGlassIntensity == .solid ? 0.0 : ABSurface.card(ABAppearance.shared.effectiveTransparency))
        let bg = NSColor.white.withAlphaComponent(alpha).cgColor
        controlsCardView?.layer?.backgroundColor = bg
        for holder in pillHolders {
            holder.layer?.backgroundColor = bg
        }
    }

    private func makeSingleLayerActionButton(title: String, symbol: String, fillColor: NSColor, action: Selector) -> NSView {
        let holder = NSView()
        holder.wantsLayer = true
        holder.layer?.backgroundColor = fillColor.cgColor
        holder.layer?.cornerRadius = 10
        holder.layer?.borderWidth = 0.75
        holder.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        holder.translatesAutoresizingMaskIntoConstraints = false

        let btn = NSButton(title: title, target: self, action: action)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        btn.imagePosition = .imageLeading
        btn.isBordered = false
        btn.focusRingType = .none
        btn.contentTintColor = .white
        btn.font = .systemFont(ofSize: 13, weight: .semibold)
        btn.translatesAutoresizingMaskIntoConstraints = false

        holder.addSubview(btn)
        NSLayoutConstraint.activate([
            holder.heightAnchor.constraint(equalToConstant: 36),
            btn.topAnchor.constraint(equalTo: holder.topAnchor),
            btn.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            btn.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            btn.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
        ])
        return holder
    }

    private func wrapControlPill(_ button: NSButton) -> NSView {
        let holder = NSView()
        holder.wantsLayer = true
        holder.layer?.backgroundColor = NSColor.white.withAlphaComponent(CGFloat(ABSurface.card(ABAppearance.shared.effectiveTransparency))).cgColor
        pillHolders.append(holder)
        holder.layer?.cornerRadius = 8
        holder.layer?.borderWidth = 0.75
        holder.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        holder.translatesAutoresizingMaskIntoConstraints = false

        button.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: holder.topAnchor),
            button.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            button.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
        ])
        return holder
    }

    private func updateTorchTint() {
        torchButton.contentTintColor = torchActive ? .systemYellow : .labelColor
        torchButton.image = NSImage(
            systemSymbolName: torchActive ? "flashlight.on.fill" : "flashlight.off.fill",
            accessibilityDescription: "Torch"
        )
    }

    @objc nonisolated private func openFeedTapped() {
        MainActor.assumeIsolated {
            WebcamFeedWindow.shared.show()
        }
    }

    @objc nonisolated private func cameraChanged() {
        MainActor.assumeIsolated {
            let idx = cameraSegment.selectedSegment
            let cams = WebcamReceiver.shared.cameras
            guard idx >= 0, idx < cams.count else { return }
            torchActive = false
            updateTorchTint()
            WebcamReceiver.shared.selectCamera(id: cams[idx].id)
            syncFromReceiver()
            WebcamFeedWindow.shared.syncFromReceiver()
        }
    }

    @objc nonisolated private func qualityChanged() {
        MainActor.assumeIsolated {
            let mode: String
            switch qualitySegment.selectedSegment {
            case 0: mode = "performance"
            case 2: mode = "fhd"
            default: mode = "hd"
            }
            WebcamReceiver.shared.setQuality(mode: mode)
        }
    }

    @objc nonisolated private func torchTapped() {
        MainActor.assumeIsolated {
            torchActive.toggle()
            updateTorchTint()
            WebcamReceiver.shared.setTorch(enabled: torchActive)
        }
    }

    @objc nonisolated private func micTapped() {
        MainActor.assumeIsolated {
            micActive.toggle()
            micButton.title = micActive ? "Mic" : "Muted"
            micButton.image = NSImage(
                systemSymbolName: micActive ? "mic.fill" : "mic.slash.fill",
                accessibilityDescription: micActive ? "Mic" : "Muted"
            )
            micButton.contentTintColor = micActive ? .systemGreen : .systemOrange
            WebcamReceiver.shared.setMic(enabled: micActive)
        }
    }

    @objc nonisolated private func zoomChanged() {
        MainActor.assumeIsolated {
            let val = zoomSlider.doubleValue
            zoomValueLabel.stringValue = String(format: "%.1fx", val)
            zoomDebounceTimer?.invalidate()
            zoomDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
                Task { @MainActor in
                    WebcamReceiver.shared.setZoom(level: val)
                }
            }
        }
    }

    @objc nonisolated private func getOBSTapped() {
        MainActor.assumeIsolated {
            if let url = URL(string: "https://obsproject.com") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc nonisolated private func stopTapped() {
        MainActor.assumeIsolated {
            WebcamReceiver.shared.stopWebcam()
            WebcamFeedWindow.shared.closeWindow()
            panel?.close()
        }
    }
}
