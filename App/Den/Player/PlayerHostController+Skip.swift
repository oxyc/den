import DenKit
import UIKit

/// A single native glass tvOS skip action. When auto-skip is counting down, pressing the button cancels
/// the skip ("Keep Watching") instead of skipping immediately; playback controls also cancel it.
@MainActor
final class SkipOverlay: UIView {
    private let button = UIButton(type: .system)
    private var currentLabel: String?
    private var currentCountdown: Int?
    private var currentCancelMode = false
    private var currentLocaleIdentifier: String?
    private var actionHandler: (() -> Void)?
    var cancelHandler: (() -> Void)?
    var isPresented: Bool { !isHidden && actionHandler != nil }
    var focusTarget: UIView { button }
    var displayedTitle: String? { button.configuration?.title }
    var displayedSubtitle: String? { button.configuration?.subtitle }

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true

        button.translatesAutoresizingMaskIntoConstraints = false
        // Give the focus engine a complete native button before the first segment supplies its real title.
        var initialConfiguration = UIButton.Configuration.glass()
        initialConfiguration.baseForegroundColor = .white
        button.configuration = initialConfiguration
        button.addTarget(self, action: #selector(pressSkip), for: .primaryActionTriggered)

        addSubview(button)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.leadingAnchor.constraint(equalTo: leadingAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func mountIfNeeded(in host: UIView) {
        guard superview == nil else { return }
        host.addSubview(self)
        NSLayoutConstraint.activate([
            trailingAnchor.constraint(equalTo: host.safeAreaLayoutGuide.trailingAnchor, constant: -72),
            bottomAnchor.constraint(equalTo: host.safeAreaLayoutGuide.bottomAnchor, constant: -72)
        ])
    }

    @discardableResult
    func update(label: String?, countdown: Int?, locale: Locale, onSkip: (() -> Void)?,
                onCancel: (() -> Void)?) -> Bool {
        let wasPresented = isPresented
        actionHandler = onSkip
        cancelHandler = onCancel
        guard let label, onSkip != nil else {
            currentLabel = nil
            currentCountdown = nil
            currentCancelMode = false
            currentLocaleIdentifier = nil
            isHidden = true
            return false
        }
        let cancelMode = countdown != nil && onCancel != nil
        updateButtonIfNeeded(label: label, countdown: countdown, cancelMode: cancelMode, locale: locale)
        isHidden = false
        return !wasPresented
    }

    private func updateButtonIfNeeded(label: String, countdown: Int?, cancelMode: Bool, locale: Locale) {
        guard label != currentLabel || countdown != currentCountdown
                || cancelMode != currentCancelMode
                || locale.identifier != currentLocaleIdentifier else { return }
        currentLabel = label
        currentCountdown = countdown
        currentCancelMode = cancelMode
        currentLocaleIdentifier = locale.identifier
        var configuration = UIButton.Configuration.glass()
        configuration.title = cancelMode ? SkipControlLocalization.keepWatching(locale: locale) : label
        configuration.subtitle = countdown.map { SkipControlLocalization.countdown($0, locale: locale) }
        configuration.image = UIImage(systemName: cancelMode ? "xmark" : "forward.end.fill")
        configuration.imagePadding = 14
        configuration.baseForegroundColor = .white
        configuration.contentInsets = NSDirectionalEdgeInsets(top: countdown == nil ? 18 : 12,
                                                              leading: 24,
                                                              bottom: countdown == nil ? 18 : 12,
                                                              trailing: 24)
        button.configuration = configuration
        if let countdown {
            button.accessibilityValue = SkipControlLocalization.automaticValue(countdown, locale: locale)
            button.accessibilityHint = cancelMode
                ? SkipControlLocalization.cancelHint(locale: locale)
                : SkipControlLocalization.automaticHint(locale: locale)
        } else {
            button.accessibilityValue = nil
            button.accessibilityHint = SkipControlLocalization.manualHint(locale: locale)
        }
    }

    @objc private func pressSkip() {
        if currentCancelMode, let cancel = cancelHandler {
            cancelHandler = nil
            cancel()
        } else {
            actionHandler?()
        }
    }

    func activate() {
        pressSkip()
    }
}

extension PlayerHostController {
    /// AVKit otherwise interprets Select as play/pause when its player surface still owns focus. The skip
    /// prompt is the sole contextual action while visible, so Select activates it even during the one
    /// focus-update frame before UIKit has moved focus onto the button.
    func consumeSkipSelectionBegan(in presses: inout Set<UIPress>) -> Bool {
        guard skipOverlay.isPresented, presses.contains(where: { $0.type == .select }) else { return false }
        consumedSkipSelect = true
        skipOverlay.activate()
        presses = presses.filter { $0.type != .select }
        return presses.isEmpty
    }

    /// Swallow the release/cancellation paired with a Select that activated Skip, or AVKit pauses on its tail.
    func consumeSkipSelectionEnd(in presses: Set<UIPress>) -> Set<UIPress> {
        guard consumedSkipSelect else { return presses }
        consumedSkipSelect = false
        return presses.filter { $0.type != .select }
    }

    /// Playback interaction is the implicit "Keep Watching" choice; the manual Skip action remains visible.
    func cancelAutoSkipIfViewerEngaged(with presses: Set<UIPress>) {
        guard let cancel = skipOverlay.cancelHandler,
              presses.contains(where: { press in
                  press.type == .playPause || press.type == .leftArrow || press.type == .rightArrow
                      || press.type == .menu
              }) else { return }
        skipOverlay.cancelHandler = nil
        cancel()
    }

    /// Show one compact Skip Intro/Credits action. A subtitle counts down when auto-skip is pending.
    func setSkip(label: String?, countdown: Int?, onSkip: (() -> Void)?, onCancel: (() -> Void)?) {
        contextualActions = []
        skipOverlay.mountIfNeeded(in: contentOverlayView ?? view)
        let wasPresented = skipOverlay.isPresented
        let appeared = skipOverlay.update(
            label: label, countdown: countdown, locale: locale, onSkip: onSkip, onCancel: onCancel
        )
        if appeared {
            DenLog.shared.notice(.player, "play[\(playTraceID)] skip prompt: state=shown "
                                 + "auto=\(countdown != nil)")
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
        } else if wasPresented, !skipOverlay.isPresented {
            DenLog.shared.notice(.player, "play[\(playTraceID)] skip prompt hidden")
        }
    }
}
