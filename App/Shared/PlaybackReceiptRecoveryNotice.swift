import DenKit
import SwiftUI

private final class PlaybackReceiptLocalizationToken: NSObject {}

/// A small cross-Apple surface for the one-shot managed-completion attempt. The state contains no media or
/// playback object and the Retry action performs one request, so presenting it cannot retain a player or poll.
struct PlaybackReceiptRecoveryNotice: View {
    private static let localizationBundle = Bundle(for: PlaybackReceiptLocalizationToken.self)
    let state: PlaybackReceiptRecoveryState
    let locale: Locale
    let taskID: String
    var bottomClearance: CGFloat = 40
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        if state != .idle {
            HStack(spacing: 12) {
                if state == .pending {
                    ProgressView().accessibilityHidden(true)
                } else {
                    Image(systemName: state == .recovered ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(state == .recovered ? .green : .yellow)
                        .accessibilityHidden(true)
                }
                Text(Self.message(for: state, locale: locale))
                    .accessibilityIdentifier("playback_receipt_recovery_message")
                if state == .failed {
                    Button(Self.localized("Retry", locale: locale), action: retry)
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint(Self.retryHint(locale: locale))
                        .accessibilityIdentifier("playback_receipt_retry")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, bottomClearance)
            .transition(.opacity)
            .task(id: taskID) {
                await Task.yield()
                guard !Task.isCancelled else { return }
                let message = Self.message(for: state, locale: locale)
                AccessibilityNotification.Announcement(message).post()
                guard state == .recovered else { return }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard !Task.isCancelled else { return }
                dismiss()
            }
        }
    }

    static func message(for state: PlaybackReceiptRecoveryState, locale: Locale) -> String {
        switch state {
        case .idle: ""
        case .pending: localized("Updating watch progress…", locale: locale)
        case .failed:
            localized("Watch progress couldn’t be updated. Your completion is still pending.", locale: locale)
        case .recovered: localized("Watch progress updated.", locale: locale)
        }
    }

    static func retryHint(locale: Locale) -> String {
        localized("Tries to update watch progress once", locale: locale)
    }

    /// `String(localized:locale:)` still follows the test runner/device's preferred localization on current tvOS.
    /// Select the app's language bundle explicitly so the active profile, not global process state, owns both the
    /// visible copy and its accessibility announcement.
    private static func localized(_ key: String, locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? locale.identifier
        guard let path = localizationBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}
