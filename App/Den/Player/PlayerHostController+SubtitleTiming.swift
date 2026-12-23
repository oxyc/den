import UIKit

@MainActor
struct SubtitleTimingState {
    var isAdjusting = false
    var exitPending = false
    let panel = UIView()
    let glass = UIVisualEffectView(effect: nil)
    let valueLabel = UILabel()
    let titleLabel = UILabel()
    let earlierLabel = UILabel()
    let laterLabel = UILabel()
    let instructionsLabel = UILabel()
}

extension PlayerHostController {
    static let subtitleTimingStep = 0.5
    static let subtitleTimingLimit = 30.0

    func refreshLocaleDependentUI() {
        // UIMenu elements are immutable snapshots. Rebuild the hidden/stale timing entry when the
        // profile changes, and relocalize the fixed HUD tree only after it has been mounted.
        refreshTrackMenu()
        if subtitleTimingState.panel.superview != nil { updateSubtitleTimingLocalizedText() }
    }

    /// Consuming a remote press and moving focus are separate on tvOS. While timing is open, keep
    /// left/right from also walking the transport highlight across Audio, Subtitles and Next Episode.
    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        if subtitleTimingState.isAdjusting,
           !Self.subtitleTimingAllowsFocusUpdate(for: context.focusHeading) {
            return false
        }
        return super.shouldUpdateFocus(in: context)
    }

    static func subtitleTimingAllowsFocusUpdate(for heading: UIFocusHeading) -> Bool {
        !heading.contains(.left) && !heading.contains(.right)
    }

    func beginSubtitleTimingAdjustment() {
        loadViewIfNeeded()
        subtitleTimingState.isAdjusting = true
        subtitleTimingState.exitPending = false
        setUpSubtitleTimingPanelIfNeeded()
        subtitleTimingState.panel.isHidden = false
        updateSubtitleTimingIndicator()
        view.bringSubviewToFront(subtitleTimingState.panel)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: subtitleTimingState.valueLabel)
        }
        let effect = UIGlassEffect(style: .clear)
        guard !UIAccessibility.isReduceMotionEnabled else {
            subtitleTimingState.glass.effect = effect
            return
        }
        subtitleTimingState.glass.effect = nil
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.subtitleTimingState.glass.effect = effect
        }
    }

    func finishSubtitleTimingAdjustment() {
        subtitleTimingState.isAdjusting = false
        subtitleTimingState.exitPending = false
        subtitleTimingState.glass.effect = nil
        subtitleTimingState.panel.isHidden = true
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }

    func updateSubtitleTimingIndicator() {
        guard subtitleTimingState.isAdjusting else { return }
        subtitleTimingState.valueLabel.text = String(format: "%+.1fs", locale: locale, subtitleTimingOffset)
        subtitleTimingState.valueLabel.accessibilityLabel = AppLocalization.string("Subtitle timing", locale: locale)
        subtitleTimingState.valueLabel.accessibilityValue = AppLocalization.format(
            "%+.1f seconds", locale: locale, arguments: [subtitleTimingOffset])
    }

    func handleSubtitleTimingPressesBegan(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard subtitleTimingState.isAdjusting else { return presses }
        var handled = Set<UIPress>()
        for press in presses {
            if let delta = Self.subtitleTimingDelta(for: press.type) {
                setSubtitleDelay(to: max(-Self.subtitleTimingLimit,
                                         min(Self.subtitleTimingLimit, subtitleTimingOffset + delta)))
                handled.insert(press)
            } else if press.type == .select || press.type == .menu {
                subtitleTimingState.exitPending = true
                handled.insert(press)
            }
        }
        return presses.subtracting(handled)
    }

    static func subtitleTimingDelta(for type: UIPress.PressType) -> Double? {
        if type == .leftArrow { return -subtitleTimingStep }
        if type == .rightArrow { return subtitleTimingStep }
        return nil
    }

    func handleSubtitleTimingPressesEnded(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard subtitleTimingState.isAdjusting else { return presses }
        let handled = presses.filter { Self.subtitleTimingPressTypes.contains($0.type) }
        if subtitleTimingState.exitPending { finishSubtitleTimingAdjustment() }
        return presses.subtracting(handled)
    }

    /// HDMI-CEC remotes can continue a held/repeated direction through `pressesChanged` after the
    /// initial `pressesBegan`. AVKit treats an unconsumed left/right change as trick play, so consume
    /// the whole lifecycle while the timing HUD owns those directions. The nudge itself remains on
    /// `pressesBegan`: one physical click is one 0.5-second step, not an OS-dependent repeat rate.
    func handleSubtitleTimingPressesChanged(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard subtitleTimingState.isAdjusting else { return presses }
        let handled = presses.filter { Self.subtitleTimingPressTypes.contains($0.type) }
        return presses.subtracting(handled)
    }

    func handleSubtitleTimingPressesCancelled(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard subtitleTimingState.isAdjusting else { return presses }
        let handled = presses.filter { Self.subtitleTimingPressTypes.contains($0.type) }
        if subtitleTimingState.exitPending { finishSubtitleTimingAdjustment() }
        return presses.subtracting(handled)
    }

    private static let subtitleTimingPressTypes: Set<UIPress.PressType> = [
        .leftArrow, .rightArrow, .select, .menu,
    ]

    private func setUpSubtitleTimingPanelIfNeeded() {
        let panel = subtitleTimingState.panel
        guard panel.superview == nil else { return }
        panel.backgroundColor = .clear
        panel.translatesAutoresizingMaskIntoConstraints = false
        // Making the container itself accessible would hide the value from the accessibility tree.
        panel.isAccessibilityElement = false
        panel.accessibilityViewIsModal = true
        panel.isUserInteractionEnabled = false

        let (glass, stack) = subtitleTimingContent()
        panel.addSubview(glass)
        glass.contentView.addSubview(stack)
        view.addSubview(panel)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            glass.topAnchor.constraint(equalTo: panel.topAnchor),
            glass.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 38),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -38),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -22),
            panel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
            panel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 54),
        ])
        let preferredWidth = panel.widthAnchor.constraint(equalToConstant: 620)
        preferredWidth.priority = .defaultHigh
        preferredWidth.isActive = true
        updateSubtitleTimingLocalizedText()
    }

    private func subtitleTimingContent() -> (UIVisualEffectView, UIStackView) {
        let glass = subtitleTimingState.glass
        glass.translatesAutoresizingMaskIntoConstraints = false
        // Liquid Glass does not infer a pleasing shape for an unconstrained effect view. Give this
        // wide HUD Apple's native continuously rounded geometry, capped so it stays a panel, not a pill.
        glass.cornerConfiguration = .capsule(maximumRadius: 32)

        subtitleTimingState.titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        subtitleTimingState.titleLabel.textColor = .secondaryLabel
        subtitleTimingState.titleLabel.textAlignment = .center

        subtitleTimingState.valueLabel.font = .monospacedDigitSystemFont(ofSize: 50, weight: .semibold)
        subtitleTimingState.valueLabel.textColor = .label
        subtitleTimingState.valueLabel.textAlignment = .center
        subtitleTimingState.valueLabel.adjustsFontSizeToFitWidth = true
        subtitleTimingState.valueLabel.minimumScaleFactor = 0.8
        subtitleTimingState.valueLabel.isAccessibilityElement = true

        let controls = subtitleTimingControls()

        let stack = UIStackView(arrangedSubviews: [subtitleTimingState.titleLabel, controls,
                                                   subtitleTimingInstructions()])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        return (glass, stack)
    }

    private func subtitleTimingControls() -> UIStackView {
        let earlier = subtitleTimingControl(symbol: "chevron.left", label: subtitleTimingState.earlierLabel)
        let later = subtitleTimingControl(symbol: "chevron.right", label: subtitleTimingState.laterLabel)
        subtitleTimingState.valueLabel.widthAnchor
            .constraint(greaterThanOrEqualToConstant: 190).isActive = true

        let controls = UIStackView(arrangedSubviews: [earlier, subtitleTimingState.valueLabel, later])
        controls.axis = .horizontal
        controls.alignment = .center
        controls.distribution = .equalCentering
        controls.spacing = 34
        return controls
    }

    private func subtitleTimingInstructions() -> UILabel {
        subtitleTimingState.instructionsLabel.font = .systemFont(ofSize: 18, weight: .medium)
        subtitleTimingState.instructionsLabel.textColor = .secondaryLabel
        subtitleTimingState.instructionsLabel.textAlignment = .center
        return subtitleTimingState.instructionsLabel
    }

    private func subtitleTimingControl(symbol: String, label: UILabel) -> UIView {
        let disc = UIView()

        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = .label
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        disc.addSubview(icon)

        NSLayoutConstraint.activate([
            disc.widthAnchor.constraint(equalToConstant: 50),
            disc.heightAnchor.constraint(equalToConstant: 50),
            icon.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 26),
        ])

        label.font = .systemFont(ofSize: 17, weight: .medium)
        label.textColor = .secondaryLabel
        label.textAlignment = .center

        let stack = UIStackView(arrangedSubviews: [disc, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 7
        return stack
    }

    private func updateSubtitleTimingLocalizedText() {
        subtitleTimingState.titleLabel.text = AppLocalization.string("Subtitle timing", locale: locale)
            .uppercased(with: locale)
        subtitleTimingState.earlierLabel.text = AppLocalization.string("Earlier", locale: locale)
        subtitleTimingState.laterLabel.text = AppLocalization.string("Later", locale: locale)
        subtitleTimingState.instructionsLabel.text = AppLocalization.string(
            "0.5 second steps · Select or Menu to finish", locale: locale
        )
        updateSubtitleTimingIndicator()
    }
}
