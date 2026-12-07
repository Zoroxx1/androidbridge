import AppKit
import Combine
import SwiftUI

/// Maps `ScreenMirrorWindow.activeTransportLabel` into a crisp tier label, dot color, and
/// hotspot warning tooltip without altering transport detection.
enum CastTierPresentation {
    enum Tone: Equatable, Sendable {
        case usb
        case wifi5
        case wifi24
        case hotspot
    }

    struct Model: Equatable, Sendable {
        let shortLabel: String
        let tone: Tone
        let tooltip: String?
    }

    static let hotspotTooltip = "Hotspot return path can stall — USB or a 5 GHz router is more reliable."

    static func model(for rawLabel: String) -> Model? {
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "USB" || trimmed.contains("(USB)") {
            return Model(shortLabel: "USB", tone: .usb, tooltip: nil)
        }
        if trimmed.contains("Hotspot") {
            return Model(shortLabel: "Hotspot", tone: .hotspot, tooltip: hotspotTooltip)
        }
        if trimmed.contains("2.4") {
            return Model(shortLabel: "2.4 GHz", tone: .wifi24, tooltip: nil)
        }
        if trimmed.contains("5 GHz") {
            return Model(shortLabel: "5 GHz", tone: .wifi5, tooltip: nil)
        }
        return Model(shortLabel: "Wireless", tone: .wifi5, tooltip: nil)
    }

    static func nsColor(for tone: Tone) -> NSColor {
        switch tone {
        case .usb: return .systemGreen
        case .wifi5: return NSColor(srgbRed: 0.0, green: 0.72, blue: 0.64, alpha: 1.0)
        case .wifi24: return .systemBlue
        case .hotspot: return NSColor(srgbRed: 0.96, green: 0.65, blue: 0.14, alpha: 1.0)
        }
    }
}

/// Compact read-only tier chip (`USB · 5 GHz · 2.4 GHz · Hotspot`) bound to `ScreenMirrorWindow.shared.activeTransportLabel`.
@MainActor
final class CastTierChip: NSView {
    private let dotView = NSView()
    private let labelField = NSTextField(labelWithString: "")
    private var cancellable: AnyCancellable?
    private var overrideTextColor: NSColor?

    var forceHidden: Bool = false {
        didSet { update(for: ScreenMirrorWindow.shared.activeTransportLabel) }
    }

    init(textColor: NSColor = NSColor(white: 0.94, alpha: 1.0), bindToShared: Bool = true) {
        self.overrideTextColor = textColor
        super.init(frame: .zero)
        setupViews()
        if bindToShared {
            cancellable = ScreenMirrorWindow.shared.$activeTransportLabel
                .receive(on: DispatchQueue.main)
                .sink { [weak self] label in
                    self?.update(for: label)
                }
            update(for: ScreenMirrorWindow.shared.activeTransportLabel)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        labelField.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        labelField.textColor = overrideTextColor ?? NSColor(white: 0.94, alpha: 1.0)
        labelField.lineBreakMode = .byClipping
        labelField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(labelField)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            labelField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 4),
            labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    func update(for rawLabel: String) {
        guard !forceHidden, let model = CastTierPresentation.model(for: rawLabel) else {
            isHidden = true
            toolTip = nil
            return
        }
        isHidden = false
        labelField.stringValue = model.shortLabel
        dotView.layer?.backgroundColor = CastTierPresentation.nsColor(for: model.tone).cgColor
        toolTip = model.tooltip
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        let textW = labelField.intrinsicContentSize.width
        return NSSize(width: max(36, ceil(6 + 6 + 4 + textW + 6)), height: 16)
    }
}

struct CastTierChipView: NSViewRepresentable {
    let rawLabel: String

    func makeNSView(context: Context) -> CastTierChip {
        let chip = CastTierChip(textColor: .labelColor, bindToShared: false)
        chip.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        chip.update(for: rawLabel)
        return chip
    }

    func updateNSView(_ nsView: CastTierChip, context: Context) {
        nsView.update(for: rawLabel)
    }
}
