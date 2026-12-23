import AetherEngine
import MediaAccessibility
import UIKit

/// The viewer's system caption style (tvOS Settings → General → Accessibility → Subtitles and Captioning),
/// resolved for Den's own subtitle label.
///
/// Den draws subtitles itself on the **software** playback path; on the native path AVPlayer renders them and
/// already honours these settings. Until CC-11 the software label was a hardcoded white 44 pt with a drop
/// shadow, which ignored every preference a caption user had deliberately set — size, face, colour,
/// background, edge. That is the one accessibility setting where the person changing it has the strongest
/// reason to.
///
/// `MACaptionAppearanceBehavior` is load-bearing: `.useValue` means the viewer explicitly chose that
/// property, `.useContentIfAvailable` means they left it alone and the content (here: Den) may choose. So an
/// untouched setting keeps Den's own default rather than being overwritten by a system fallback.
enum CaptionAppearance {
    /// Point size that the viewer's relative-character-size multiplier scales. Matches the previous
    /// hardcoded size, so a viewer who has changed nothing sees exactly what they saw before.
    static let baseFontSize: CGFloat = 44

    struct Style {
        var font: UIFont
        var foreground: UIColor
        /// nil ⇒ draw no background box (Den's default: a shadow instead, which occludes less of the frame).
        var background: UIColor?
        var edge: MACaptionAppearanceTextEdgeStyle
        /// The box behind the whole caption block, as opposed to `background` behind each run of text.
        /// nil ⇒ no window (the system default: its opacity is zero until the viewer sets one).
        var window: UIColor?
        var windowCornerRadius: CGFloat = 0
    }

    /// Posted when the viewer changes any caption setting while Den is running.
    static var settingsChanged: Notification.Name {
        Notification.Name(kMACaptionAppearanceSettingsChangedNotification as String)
    }

    static func current(domain: MACaptionAppearanceDomain = .user) -> Style {
        Style(font: resolvedFont(domain),
              foreground: resolvedForeground(domain),
              background: resolvedBackground(domain),
              edge: resolvedEdge(domain),
              window: resolvedWindow(domain),
              windowCornerRadius: resolvedWindowCornerRadius(domain))
    }

    /// Build the drawn text. Stroke and shadow are per-run attributes rather than `UILabel` properties
    /// because `UILabel` can only do a shadow — a `.uniform` outline, the most legible edge style over
    /// bright video, needs an attributed string.
    static func attributedText(_ text: String, style: Style) -> NSAttributedString {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: style.font,
            .foregroundColor: style.foreground,
        ]
        if let background = style.background {
            // A per-run background hugs the glyphs instead of filling the whole (centred, multi-line) label
            // rect, which is what a caption box is supposed to look like.
            attributes[.backgroundColor] = background
        }
        switch style.edge {
        case .uniform:
            // Negative width = stroke *and* fill; a positive width would draw the outline only.
            attributes[.strokeColor] = UIColor.black
            attributes[.strokeWidth] = -3.0
        case .dropShadow, .raised, .depressed:
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black
            // Raised/depressed differ only in which way the offset points; both read as relief.
            shadow.shadowOffset = style.edge == .depressed ? CGSize(width: 0, height: -2) : CGSize(width: 0, height: 2)
            shadow.shadowBlurRadius = style.edge == .dropShadow ? 4 : 0
            attributes[.shadow] = shadow
        case .none, .undefined:
            break
        @unknown default:
            break
        }
        return NSAttributedString(string: text, attributes: attributes)
    }

    /// Preserve semantic emphasis from AetherEngine's parsed rich-text runs while retaining the
    /// viewer's system caption face, size, colours and edge treatment as the base style.
    static func attributedText(_ runs: [SubtitleTextRun], style: Style) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in runs {
            let piece = NSMutableAttributedString(attributedString: attributedText(run.text, style: style))
            var traits = style.font.fontDescriptor.symbolicTraits
            if run.isItalic { traits.insert(.traitItalic) }
            if run.isBold { traits.insert(.traitBold) }
            if run.isItalic || run.isBold,
               let descriptor = style.font.fontDescriptor.withSymbolicTraits(traits) {
                piece.addAttribute(.font, value: UIFont(descriptor: descriptor, size: style.font.pointSize),
                                   range: NSRange(location: 0, length: piece.length))
            }
            if run.isUnderlined {
                piece.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                                   range: NSRange(location: 0, length: piece.length))
            }
            result.append(piece)
        }
        return result
    }

    // MARK: - Resolution

    private static func resolvedFont(_ domain: MACaptionAppearanceDomain) -> UIFont {
        var sizeBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let scale = MACaptionAppearanceGetRelativeCharacterSize(domain, &sizeBehavior)
        let size = baseFontSize * (scale > 0 ? scale : 1)
        var behavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let descriptor = MACaptionAppearanceCopyFontDescriptorForStyle(domain, &behavior, .default)
            .takeRetainedValue()
        guard behavior == .useValue else {
            // Face untouched — keep Den's default face, but still honour the size multiplier, which is a
            // separate setting with no behavior flag of its own.
            return .systemFont(ofSize: size, weight: .medium)
        }
        return UIFont(descriptor: descriptor, size: size)
    }

    private static func resolvedForeground(_ domain: MACaptionAppearanceDomain) -> UIColor {
        var colorBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let cgColor = MACaptionAppearanceCopyForegroundColor(domain, &colorBehavior).takeRetainedValue()
        guard colorBehavior == .useValue else { return .white }
        var opacityBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let opacity = MACaptionAppearanceGetForegroundOpacity(domain, &opacityBehavior)
        let color = UIColor(cgColor: cgColor)
        return opacityBehavior == .useValue ? color.withAlphaComponent(opacity) : color
    }

    private static func resolvedBackground(_ domain: MACaptionAppearanceDomain) -> UIColor? {
        var colorBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let cgColor = MACaptionAppearanceCopyBackgroundColor(domain, &colorBehavior).takeRetainedValue()
        guard colorBehavior == .useValue else { return nil }
        var opacityBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let opacity = MACaptionAppearanceGetBackgroundOpacity(domain, &opacityBehavior)
        let color = UIColor(cgColor: cgColor)
        return opacityBehavior == .useValue ? color.withAlphaComponent(opacity) : color
    }

    private static func resolvedWindow(_ domain: MACaptionAppearanceDomain) -> UIColor? {
        var colorBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let cgColor = MACaptionAppearanceCopyWindowColor(domain, &colorBehavior).takeRetainedValue()
        var opacityBehavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let opacity = MACaptionAppearanceGetWindowOpacity(domain, &opacityBehavior)
        // Either property set by the viewer asks for a window; a window they left at zero opacity is none.
        guard colorBehavior == .useValue || opacityBehavior == .useValue, opacity > 0 else { return nil }
        return UIColor(cgColor: cgColor).withAlphaComponent(opacity)
    }

    private static func resolvedWindowCornerRadius(_ domain: MACaptionAppearanceDomain) -> CGFloat {
        var behavior = MACaptionAppearanceBehavior.useContentIfAvailable
        return max(0, MACaptionAppearanceGetWindowRoundedCornerRadius(domain, &behavior))
    }

    private static func resolvedEdge(_ domain: MACaptionAppearanceDomain) -> MACaptionAppearanceTextEdgeStyle {
        var behavior = MACaptionAppearanceBehavior.useContentIfAvailable
        let edge = MACaptionAppearanceGetTextEdgeStyle(domain, &behavior)
        // Untouched ⇒ Den's own default, a drop shadow: subtitles sit over video, and unedged text is
        // unreadable against a bright frame.
        return behavior == .useValue ? edge : .dropShadow
    }
}
