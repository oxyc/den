import DenKit
import DenLibraryClient
import SwiftUI

enum MobilePreferenceDraft {
    static func resolved<Value>(_ draft: Value?, authoritative: Value) -> Value {
        draft ?? authoritative
    }

    @discardableResult
    static func finish<Value: Equatable>(
        _ draft: inout Value?, requested: Value, saved: Bool, authoritative: Value?
    ) -> Bool {
        // A slower response for an older interaction must never overwrite the user's newer visible choice.
        guard draft == requested else { return false }
        // The session is authoritative again once this exact request completes. Keeping a copied rollback value as
        // a draft would shadow later cross-device/session updates indefinitely.
        draft = nil
        // A false result can mean authority became unavailable. If the current authority nevertheless contains
        // the requested value, the operation is genuinely settled rather than a known failure.
        return !saved && authoritative != requested
    }
}

/// The first writable profile-scoped Settings slice. The session owns both authorization and storage; this view
/// never mirrors values into device-local defaults.
struct MobilePlaybackPreferencesView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    @State private var draftAutoSkip: Bool?
    @State private var draftAutoplay: Bool?
    @State private var draftInterfaceLanguage: InterfaceLanguage?
    @Environment(\.locale) private var locale
    @State private var draftAudioLanguage: String?
    @State private var draftSubtitlePreference: String?
    @State private var draftShownSubtitleLanguages: Set<String>?
    @State private var draftMaxSubtitles: Int?
    @State private var feedback = MobileSettingsOperationFeedback()

    var body: some View {
        Section {
            Picker("Interface language", selection: interfaceLanguage) {
                ForEach(InterfaceLanguage.allCases, id: \.self) { language in
                    Text(language.selfName).tag(language)
                }
            }
            .accessibilityIdentifier("settings_interface_language")
            Picker("Audio language", selection: audioLanguage) {
                Text("Original").tag("")
                if let code = uncommonAudioLanguage {
                    Text(languageName(code)).tag(code)
                }
                ForEach(LanguageCatalog.common, id: \.code) { language in
                    Text(language.name).tag(language.code)
                }
            }
            .accessibilityIdentifier("settings_audio_language")
            Picker("Subtitle language", selection: subtitlePreference) {
                Text("Automatic").tag("automatic")
                Text("Off").tag("off")
                if let code = uncommonSubtitleLanguage {
                    Text(languageName(code)).tag("language:\(code)")
                }
                ForEach(LanguageCatalog.common, id: \.code) { language in
                    Text(language.name).tag("language:\(language.code)")
                }
            }
            .accessibilityIdentifier("settings_subtitle_language")
            DisclosureGroup("Shown subtitle languages") {
                ForEach(uncommonShownSubtitleLanguages, id: \.self) { code in
                    Toggle(languageName(code), isOn: shownSubtitleLanguage(code))
                }
                ForEach(LanguageCatalog.common, id: \.code) { language in
                    Toggle(language.name, isOn: shownSubtitleLanguage(language.code))
                }
            }
            Picker("Tracks per language", selection: maxSubtitles) {
                ForEach([1, 3, 5, 0], id: \.self) { count in
                    Text(count == 0 ? "All" : "\(count)").tag(count)
                }
            }
            .accessibilityIdentifier("settings_max_subtitles")
            Toggle("Skip intros and credits automatically", isOn: autoSkip)
                .accessibilityIdentifier("settings_auto_skip")
            Toggle("Autoplay trailers", isOn: autoplayTrailers)
                .accessibilityIdentifier("settings_autoplay_trailers")
        } header: {
            Text("Playback")
        } footer: {
            Text(syncMessage + " " + MobileLocalization.string(
                // swiftlint:disable:next line_length
                "Automatic subtitles follow the interface language. Audio stays Original unless you choose a dub. This also controls muted billboard and detail-page trailers on this device.",
                locale: locale
            ))
        }
        .disabled(session.playbackPreferences == nil)
        MobileSettingsFailureSection(feedback: feedback)
            .onAppear { presentFeedback() }
            .onDisappear { feedback.deactivate() }
            .onChange(of: session.settingsAuthorityIdentity) { _, _ in activateFeedback() }
    }

    private var autoSkip: Binding<Bool> {
        Binding(
            get: { draftAutoSkip ?? session.playbackPreferences?.autoSkipSegments ?? false },
            set: { value in
                draftAutoSkip = value
                let ticket = begin("playback.autoSkip") { self.autoSkip.wrappedValue = value }
                Task {
                    let saved = await session.setAutoSkipSegments(value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftAutoSkip, requested: value, saved: saved,
                        authoritative: session.playbackPreferences?.autoSkipSegments
                    )
                    finish(ticket, saved: !failed) { self.autoSkip.wrappedValue = value }
                }
            }
        )
    }

    private var interfaceLanguage: Binding<InterfaceLanguage> {
        Binding(
            get: { draftInterfaceLanguage ?? session.presentationInterfaceLanguage ?? .english },
            set: { value in
                draftInterfaceLanguage = value
                let ticket = begin("playback.interfaceLanguage") { self.interfaceLanguage.wrappedValue = value }
                Task {
                    let saved = await session.setInterfaceLanguage(value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftInterfaceLanguage, requested: value, saved: saved,
                        authoritative: session.presentationInterfaceLanguage
                    )
                    finish(ticket, saved: !failed) { self.interfaceLanguage.wrappedValue = value }
                }
            }
        )
    }

    private var audioLanguage: Binding<String> {
        Binding(
            get: { draftAudioLanguage ?? session.playbackPreferences?.preferredAudioLanguage ?? "" },
            set: { value in
                draftAudioLanguage = value
                let ticket = begin("playback.audioLanguage") { self.audioLanguage.wrappedValue = value }
                Task {
                    let saved = await session.setPreferredAudioLanguage(value.isEmpty ? nil : value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftAudioLanguage, requested: value, saved: saved,
                        authoritative: session.playbackPreferences.map { $0.preferredAudioLanguage ?? "" }
                    )
                    finish(ticket, saved: !failed) { self.audioLanguage.wrappedValue = value }
                }
            }
        )
    }

    private var subtitlePreference: Binding<String> {
        Binding(
            get: {
                if let draftSubtitlePreference { return draftSubtitlePreference }
                return switch session.playbackPreferences?.subtitlePreference ?? .automatic {
                case .automatic: "automatic"
                case .off: "off"
                case .language(let code): "language:\(code)"
                }
            },
            set: { value in
                draftSubtitlePreference = value
                let ticket = begin("playback.subtitleLanguage") { self.subtitlePreference.wrappedValue = value }
                let choice: SubtitlePreferenceChoice
                if value == "automatic" {
                    choice = .automatic
                } else if value == "off" {
                    choice = .off
                } else {
                    choice = .language(String(value.dropFirst("language:".count)))
                }
                Task {
                    let saved = await session.setSubtitlePreference(choice, from: library)
                    let authoritative = session.playbackPreferences.map { preferences in
                        switch preferences.subtitlePreference {
                        case .automatic: "automatic"
                        case .off: "off"
                        case .language(let code): "language:\(code)"
                        }
                    }
                    let failed = MobilePreferenceDraft.finish(
                        &draftSubtitlePreference, requested: value, saved: saved,
                        authoritative: authoritative
                    )
                    finish(ticket, saved: !failed) { self.subtitlePreference.wrappedValue = value }
                }
            }
        )
    }

    private func shownSubtitleLanguage(_ code: String) -> Binding<Bool> {
        Binding(
            get: {
                (draftShownSubtitleLanguages
                    ?? Set(session.playbackPreferences?.shownSubtitleLanguages ?? [])).contains(code)
            },
            set: { enabled in
                var values = draftShownSubtitleLanguages
                    ?? Set(session.playbackPreferences?.shownSubtitleLanguages ?? [])
                if enabled { values.insert(code) } else { values.remove(code) }
                draftShownSubtitleLanguages = values
                let ticket = begin("playback.shownSubtitleLanguages") {
                    shownSubtitleLanguage(code).wrappedValue = enabled
                }
                Task {
                    let saved = await session.setShownSubtitleLanguages(values.sorted(), from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftShownSubtitleLanguages, requested: values, saved: saved,
                        authoritative: session.playbackPreferences.map { Set($0.shownSubtitleLanguages) }
                    )
                    finish(ticket, saved: !failed) { shownSubtitleLanguage(code).wrappedValue = enabled }
                }
            }
        )
    }

    private var maxSubtitles: Binding<Int> {
        Binding(
            get: { draftMaxSubtitles ?? session.playbackPreferences?.maxSubtitlesPerLanguage ?? 3 },
            set: { value in
                draftMaxSubtitles = value
                let ticket = begin("playback.maxSubtitles") { self.maxSubtitles.wrappedValue = value }
                Task {
                    let saved = await session.setMaxSubtitlesPerLanguage(value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftMaxSubtitles, requested: value, saved: saved,
                        authoritative: session.playbackPreferences?.maxSubtitlesPerLanguage
                    )
                    finish(ticket, saved: !failed) { self.maxSubtitles.wrappedValue = value }
                }
            }
        )
    }

    private var commonLanguageCodes: Set<String> {
        Set(LanguageCatalog.common.map(\.code))
    }

    private var uncommonAudioLanguage: String? {
        guard let code = session.playbackPreferences?.preferredAudioLanguage,
              !commonLanguageCodes.contains(code) else { return nil }
        return code
    }

    private var uncommonSubtitleLanguage: String? {
        guard case .language(let code) = session.playbackPreferences?.subtitlePreference,
              !commonLanguageCodes.contains(code) else { return nil }
        return code
    }

    private var uncommonShownSubtitleLanguages: [String] {
        (session.playbackPreferences?.shownSubtitleLanguages ?? [])
            .filter { !commonLanguageCodes.contains($0) }.sorted()
    }

    private func languageName(_ code: String) -> String {
        LanguageCatalog.name(code).map { "\($0) (\(code))" } ?? code.uppercased()
    }

    private var autoplayTrailers: Binding<Bool> {
        Binding(
            get: { draftAutoplay ?? session.playbackPreferences?.autoplayTrailers ?? true },
            set: { value in
                draftAutoplay = value
                let ticket = begin("playback.autoplayTrailers") { self.autoplayTrailers.wrappedValue = value }
                Task {
                    let saved = await session.setAutoplayTrailers(value, from: library)
                    let failed = MobilePreferenceDraft.finish(
                        &draftAutoplay, requested: value, saved: saved,
                        authoritative: session.playbackPreferences?.autoplayTrailers
                    )
                    finish(ticket, saved: !failed) { self.autoplayTrailers.wrappedValue = value }
                }
            }
        )
    }

    private var syncMessage: String {
        MobileLocalization.string(session.playbackPreferences == nil
            ? "Read-only until Den confirms the active profile’s encrypted settings are fully up to date."
            : "These choices follow this profile across Den on mobile, web, and TV.", locale: locale)
    }

    private var feedbackScope: MobileSettingsOperationFeedback.Scope? {
        guard session.playbackPreferences != nil, let authority = session.settingsAuthorityIdentity else { return nil }
        return .init(library: ObjectIdentifier(library), authority: authority)
    }

    private func activateFeedback() {
        if let feedbackScope { feedback.activate(feedbackScope) } else { feedback.deactivate() }
    }

    private func presentFeedback() {
        if let feedbackScope { feedback.present(feedbackScope) } else { feedback.deactivate() }
    }

    private func begin(_ operation: String, retry: @escaping () -> Void)
        -> MobileSettingsOperationFeedback.Ticket? {
        guard let feedbackScope else { return nil }
        return feedback.begin(operation: operation, scope: feedbackScope, retry: retry)
    }

    private func finish(_ ticket: MobileSettingsOperationFeedback.Ticket?, saved: Bool,
                        retry: @escaping () -> Void) {
        guard let ticket else { return }
        feedback.finish(
            ticket, saved: saved, currentScope: feedbackScope,
            message: "Couldn’t save this change. Your current setting is still shown.", retry: retry
        )
    }
}
