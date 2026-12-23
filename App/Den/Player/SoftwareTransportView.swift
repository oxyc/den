import DenKit
import UIKit

/// The transport for the software decode path (VX-15).
///
/// AVKit builds its scrubber from an `AVPlayer`, and on the software path there isn't one — the engine
/// decodes and renders itself. AVKit is then left describing nothing: no position, no duration, no
/// scrubber, and a spinner over a picture that is playing perfectly well. Den's answer used to be to hide
/// the whole transport, which also hid the controls that DO work.
///
/// So this draws the part AVKit cannot: where you are, how long the thing is, and how far through. It is
/// deliberately **not focusable** — AVKit's own controls still own focus for the track menu, and a second
/// focusable layer over the player is how tvOS focus gets lost. It is driven entirely by presses the host
/// controller already receives, and by the playback clock.
final class SoftwareTransportView: UIView {
    private let elapsedLabel = UILabel()
    private let remainingLabel = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let stateGlyph = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a nib") }

    private func build() {
        // Never in the focus path: the engine's render view is behind this, and AVKit's controls are in
        // front. Taking focus here would strand the Menu button and the track menu with it.
        isUserInteractionEnabled = false
        translatesAutoresizingMaskIntoConstraints = false

        for label in [elapsedLabel, remainingLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 24, weight: .medium)
            label.textColor = .white
            // A timecode over a bright frame is unreadable without one; a shadow costs nothing and needs
            // no plate behind it.
            label.shadowColor = .black
            label.shadowOffset = CGSize(width: 0, height: 1)
        }
        remainingLabel.textAlignment = .right

        progress.progressTintColor = .white
        progress.trackTintColor = UIColor.white.withAlphaComponent(0.25)

        stateGlyph.tintColor = .white
        stateGlyph.contentMode = .scaleAspectFit

        // One element for VoiceOver ("Playing, 12:34 elapsed, 1:02:03 remaining") rather than a glyph named
        // "play fill", two bare timecodes and an unlabelled bar. Set per update below.
        isAccessibilityElement = true
        accessibilityTraits = .updatesFrequently

        let row = UIStackView(arrangedSubviews: [stateGlyph, elapsedLabel, progress, remainingLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 20
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            stateGlyph.widthAnchor.constraint(equalToConstant: 28),
            stateGlyph.heightAnchor.constraint(equalToConstant: 28),
            progress.heightAnchor.constraint(equalToConstant: 6),
        ])
    }

    /// Redraw from the clock. `position` and `duration` are the engine's, in seconds.
    func update(position: Double, duration: Double, isPaused: Bool) {
        let clamped = duration > 0 ? min(max(position, 0), duration) : max(position, 0)
        elapsedLabel.text = Timecode.string(clamped)
        // Remaining, not total: the question during a film is how much is left, and the total is already
        // implied by the bar. A duration the engine hasn't resolved yet shows nothing rather than "0:00".
        remainingLabel.text = duration > 0 ? "-" + Timecode.string(duration - clamped) : ""
        progress.progress = duration > 0 ? Float(clamped / duration) : 0
        progress.isHidden = duration <= 0
        stateGlyph.image = UIImage(systemName: isPaused ? "pause.fill" : "play.fill")
        accessibilityLabel = isPaused ? "Paused" : "Playing"
        accessibilityValue = duration > 0
            ? "\(Timecode.string(clamped)) elapsed, \(Timecode.string(duration - clamped)) remaining"
            : "\(Timecode.string(clamped)) elapsed"
    }

    /// Where a ±`step` seek from `position` lands, kept inside the media.
    ///
    /// Clamped just short of the end rather than to it: seeking to the last frame wedges the engine in the
    /// same way a resume point past the end does (see `ResumePolicy.clampedResume`).
    static func seekTarget(from position: Double, by step: Double, duration: Double,
                           endGuard: Double = 5) -> Double {
        let target = position + step
        guard duration > 0 else { return max(0, target) }
        return min(max(0, target), max(0, duration - endGuard))
    }
}
