import SwiftUI
import UIKit

/// The iPhone/iPad timing editor is a real UIKit modal boundary hosted by the mobile player's SwiftUI sheet.
/// Keeping its fixed control tree separate from the 4 Hz playback observation path avoids rebuilding it per cue.
@MainActor
final class MobileSubtitleTimingViewController: UIViewController {
    static let step = 0.5
    static let limit = 30.0

    private(set) var offset: Double
    private(set) var locale: Locale
    private let onChange: (Double) -> Double?
    private let onDone: () -> Void
    private let voiceOverRunning: () -> Bool
    private let postAccessibility: (UIAccessibility.Notification, Any?) -> Void
    private let valueLabel = UILabel()
    private let titleLabel = UILabel()
    private let instructionsLabel = UILabel()
    private let earlierButton = UIButton()
    private let laterButton = UIButton()
    private let doneButton = UIButton()

    init(
        offset: Double,
        locale: Locale = .current,
        onChange: @escaping (Double) -> Double?,
        onDone: @escaping () -> Void,
        voiceOverRunning: @escaping () -> Bool = { UIAccessibility.isVoiceOverRunning },
        postAccessibility: @escaping (UIAccessibility.Notification, Any?) -> Void = {
            UIAccessibility.post(notification: $0, argument: $1)
        }
    ) {
        self.offset = Self.clamped(offset)
        self.locale = locale
        self.onChange = onChange
        self.onDone = onDone
        self.voiceOverRunning = voiceOverRunning
        self.postAccessibility = postAccessibility
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    convenience init(
        session: MobileNativePlayerSession,
        lease: MobileNativePlayerSession.SubtitleTimingLease,
        locale: Locale = .current,
        ownsSession: @escaping () -> Bool,
        onDone: @escaping () -> Void,
        voiceOverRunning: @escaping () -> Bool = { UIAccessibility.isVoiceOverRunning },
        postAccessibility: @escaping (UIAccessibility.Notification, Any?) -> Void = {
            UIAccessibility.post(notification: $0, argument: $1)
        }
    ) {
        self.init(
            offset: lease.initialOffset,
            locale: locale,
            onChange: { value in
                guard ownsSession() else { return nil }
                return session.setSubtitleTimingOffset(value, lease: lease)
            },
            onDone: onDone,
            voiceOverRunning: voiceOverRunning,
            postAccessibility: postAccessibility
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.isAccessibilityElement = false
        view.accessibilityViewIsModal = true

        configureTextLabel(titleLabel, style: .headline)

        let valueFont = UIFont.monospacedDigitSystemFont(ofSize: 42, weight: .semibold)
        valueLabel.font = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: valueFont)
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.7
        valueLabel.textAlignment = .center
        valueLabel.isAccessibilityElement = true
        configureTimingButton(earlierButton, symbol: "chevron.left", delta: -Self.step)
        configureTimingButton(laterButton, symbol: "chevron.right", delta: Self.step)
        let controls = UIStackView(arrangedSubviews: [earlierButton, valueLabel, laterButton])
        controls.axis = .horizontal
        controls.alignment = .center
        controls.distribution = .equalCentering
        controls.spacing = 8

        configureTextLabel(instructionsLabel, style: .body)
        instructionsLabel.textColor = .secondaryLabel

        var doneConfiguration = UIButton.Configuration.filled()
        doneConfiguration.cornerStyle = .capsule
        doneButton.configuration = doneConfiguration
        doneButton.addAction(UIAction { [weak self] _ in
            self?.onDone()
        }, for: .primaryActionTriggered)
        doneButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        let stack = UIStackView(arrangedSubviews: [titleLabel, controls, instructionsLabel, doneButton])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
            earlierButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
            laterButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
        ])
        updateLocalizedText()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if voiceOverRunning() {
            postAccessibility(.screenChanged, valueLabel)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if voiceOverRunning() {
            postAccessibility(.screenChanged, nil)
        }
    }

    func setOffset(_ value: Double) {
        let clamped = Self.clamped(value)
        guard clamped != offset else { return }
        offset = clamped
        if isViewLoaded { updateValue() }
    }

    func setLocale(_ locale: Locale) {
        guard locale.identifier != self.locale.identifier else { return }
        self.locale = locale
        if isViewLoaded { updateLocalizedText() }
    }

    private func configureTimingButton(_ button: UIButton, symbol: String, delta: Double) {
        var configuration = UIButton.Configuration.tinted()
        configuration.image = UIImage(systemName: symbol)
        configuration.imagePlacement = .top
        configuration.imagePadding = 7
        configuration.cornerStyle = .capsule
        button.configuration = configuration
        button.addAction(UIAction { [weak self] _ in
            self?.adjust(by: delta)
        }, for: .primaryActionTriggered)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
    }

    private func configureTextLabel(_ label: UILabel, style: UIFont.TextStyle) {
        label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
    }

    private func updateLocalizedText() {
        let timing = MobileLocalization.string("Subtitle timing", locale: locale)
        titleLabel.text = timing
        valueLabel.accessibilityLabel = timing
        setButtonTitle(MobileLocalization.string("Earlier", locale: locale), for: earlierButton)
        setButtonTitle(MobileLocalization.string("Later", locale: locale), for: laterButton)
        let adjustmentHint = MobileLocalization.string(
            "Adjusts subtitle timing by 0.5 seconds", locale: locale
        )
        earlierButton.accessibilityHint = adjustmentHint
        laterButton.accessibilityHint = adjustmentHint
        instructionsLabel.text = MobileLocalization.string("0.5 second steps", locale: locale)
        setButtonTitle(MobileLocalization.string("Done", locale: locale), for: doneButton)
        doneButton.accessibilityHint = MobileLocalization.string(
            "Returns to playback controls", locale: locale
        )
        updateValue()
    }

    private func setButtonTitle(_ title: String, for button: UIButton) {
        button.configuration?.title = title
        button.accessibilityLabel = title
    }

    private func adjust(by delta: Double) {
        let requested = Self.clamped(offset + delta)
        guard let accepted = onChange(requested) else {
            onDone()
            return
        }
        offset = Self.clamped(accepted)
        updateValue()
        if voiceOverRunning() {
            postAccessibility(.announcement, valueLabel.accessibilityValue)
        }
    }

    private func updateValue() {
        valueLabel.text = String(format: "%+.1fs", locale: locale, offset)
        valueLabel.accessibilityValue = MobileLocalization.format(
            "%+.1f seconds", locale: locale, offset
        )
    }

    private static func clamped(_ value: Double) -> Double {
        max(-limit, min(limit, value.isFinite ? value : 0))
    }
}

struct MobileSubtitleTimingEditor: UIViewControllerRepresentable {
    let session: MobileNativePlayerSession
    let lease: MobileNativePlayerSession.SubtitleTimingLease
    let ownsSession: () -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    func makeUIViewController(context: Context) -> MobileSubtitleTimingViewController {
        let dismiss = dismiss
        return MobileSubtitleTimingViewController(
            session: session, lease: lease, locale: locale, ownsSession: ownsSession,
            onDone: { dismiss() }
        )
    }

    func updateUIViewController(_ controller: MobileSubtitleTimingViewController, context: Context) {
        controller.setLocale(locale)
        guard ownsSession(), let offset = session.subtitleTimingOffset(for: lease) else {
            let dismiss = dismiss
            DispatchQueue.main.async { dismiss() }
            return
        }
        controller.setOffset(offset)
    }
}
