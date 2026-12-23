import DenKit
import DenLibraryClient
import SwiftUI

enum MobileRemotePlaybackPresentation {
    /// Visible remote clocks update at four Hz. Extending stale retention from 45 to 75 seconds can therefore add
    /// at most 120 callbacks per mounted surface after an ungraceful stop; ordinary replacement removes that tail.
    static let tickInterval: TimeInterval = 0.25

    static func episode(_ playback: PairedLibrarySession.RemotePlayback) -> String? {
        guard let season = playback.season, let episode = playback.episode else { return nil }
        return "S\(season) · E\(episode)"
    }
}

/// The compact web-parity remote: one exact playback receipt, its live/frozen clock and guarded transport.
/// Queue keys and media coordinates remain inside `PairedLibrarySession`.
struct MobileRemotePlaybackWidget: View {
    let state: MobileAppState
    let session: PairedLibrarySession
    let library: LibraryModel
    let playback: PairedLibrarySession.RemotePlayback
    var controlPlayback: PairedLibrarySession.RemotePlayback?
    var showsContentTitle = false

    @State private var controls = MobilePlaybackModel()
    @State private var optimisticPlaying: Bool?
    @State private var frozenAt = Date()
    @Environment(\.mobilePresentationActivity) private var presentationActivity

    private var context: MobileContentContext { MobileContentContext(state: state, library: library) }

    var body: some View {
        Group {
            if presentationActivity.allowsWork {
                TimelineView(.periodic(from: .now, by: MobileRemotePlaybackPresentation.tickInterval)) { timeline in
                    content(now: timeline.date, recordsTick: true)
                }
            } else {
                content(now: frozenAt, recordsTick: false)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius))
        .onChange(of: playback) { _, _ in optimisticPlaying = nil }
        .onChange(of: controlPlayback) { _, _ in optimisticPlaying = nil }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            guard !active else { return }
            frozenAt = Date()
            controls.invalidate()
        }
        .onDisappear { controls.invalidate() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mobile_remote_playback")
    }

    private func content(now: Date, recordsTick: Bool) -> some View {
#if DEBUG
        if recordsTick { MobilePresentationWorkAudit.record(.tick, surface: "remote-playback") }
#endif
        let displayPlayback = controlPlayback ?? playback
        let playing = optimisticPlaying ?? displayPlayback.requestedPlaying
            ?? displayPlayback.isPlaying(now: now)
        let active = displayPlayback.isLive(now: now)
        return HStack(spacing: 14) {
            status(playback: displayPlayback, now: now, playing: playing)
                .layoutPriority(1)
            Spacer(minLength: 4)
            if let controlPlayback {
                transport(playback: controlPlayback, active: active, playing: playing)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func status(
        playback: PairedLibrarySession.RemotePlayback, now: Date, playing: Bool
    ) -> some View {
        Group {
            if let controlPlayback {
                Button { send(playing ? .pause : .play, playback: controlPlayback) } label: {
                    statusLabel(playback: playback, now: now, playing: playing)
                }
                .buttonStyle(.plain)
                .disabled(controls.isBusy)
                .accessibilityHint(playing ? "Pauses playback on the TV" : "Resumes playback on the TV")
            } else {
                statusLabel(playback: playback, now: now, playing: playing)
            }
        }
    }

    private func statusLabel(
        playback: PairedLibrarySession.RemotePlayback, now: Date, playing: Bool
    ) -> some View {
            HStack(spacing: 12) {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .frame(width: 28, height: 28)
                    .background(.white.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Group {
                        if let notice = Self.notice(for: playback.confirmation) {
                            Text(notice)
                        } else {
                            Text(statusTitle(playing: playing))
                        }
                    }
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                    HStack(spacing: 7) {
                        if showsContentTitle { Text(playback.title).lineLimit(1) }
                        if let episode = MobileRemotePlaybackPresentation.episode(playback) { Text(episode) }
                        if let seconds = playback.estimatedSeconds(now: now) {
                            Text(Timecode.string(seconds)).monospacedDigit()
                        }
                    }
                    .font(.caption).foregroundStyle(MobileTheme.muted)
                    if let fraction = playback.fraction {
                        GeometryReader { geometry in
                            Capsule().fill(.white.opacity(0.2))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(MobileTheme.foreground)
                                        .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                                }
                        }
                        .frame(height: 3).frame(maxWidth: 220)
                        .accessibilityHidden(true)
                    }
                }
            }
            .contentShape(Rectangle())
    }

    private func transport(
        playback: PairedLibrarySession.RemotePlayback, active: Bool, playing: Bool
    ) -> some View {
        HStack(spacing: 4) {
            if active {
                transportButton(.skip(seconds: -10), playback: playback,
                                symbol: "gobackward.10", label: "Skip back 10 seconds")
            }
            transportButton(playing ? .pause : .play, playback: playback,
                            symbol: playing ? "pause.fill" : "play.fill",
                            label: playing ? "Pause on TV" : "Resume on TV", primary: true)
            if active {
                transportButton(.skip(seconds: 10), playback: playback,
                                symbol: "goforward.10", label: "Skip ahead 10 seconds")
            }
        }
    }

    private func transportButton(
        _ intent: MobilePlaybackModel.ControlIntent, playback: PairedLibrarySession.RemotePlayback,
        symbol: String, label: String, primary: Bool = false
    ) -> some View {
        Button { send(intent, playback: playback) } label: {
            Group {
                if controls.isBusy, primary { ProgressView().controlSize(.small).accessibilityLabel("Loading") } else { Image(systemName: symbol) }
            }
            .font(.subheadline.weight(.bold))
            .foregroundStyle(primary ? MobileTheme.onAccent : MobileTheme.foreground)
            .frame(width: primary ? 38 : 34, height: primary ? 38 : 34)
            .background(primary ? MobileTheme.accent : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(controls.isBusy)
        .accessibilityLabel(label)
    }

    private func send(
        _ intent: MobilePlaybackModel.ControlIntent, playback: PairedLibrarySession.RemotePlayback
    ) {
        let expected = item
        guard presentationActivity.allowsWork,
              let presentation = library.presentationLease(for: expected.identifier) else { return }
        if intent == .play { optimisticPlaying = true }
        if intent == .pause { optimisticPlaying = false }
        Task {
            await controls.control(
                intent, playback: playback,
                expected: .init(item: expected, episode: episode), session: session,
                context: .init(
                    state: state, library: library, authority: context, presentation: presentation
                )
            )
            if case .failed = controls.phase { optimisticPlaying = nil }
        }
    }

    private var item: MediaItem {
        MediaItem(identifier: playback.identifier, title: playback.title, overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }

    private var episode: EpisodeCoord? {
        guard let season = playback.season, let episode = playback.episode else { return nil }
        return EpisodeCoord(season: season, episode: episode)
    }

    /// What the TV has said to the last command, while it is not simply playing or paused.
    static func notice(for confirmation: PairedLibrarySession.RemotePlayback.Confirmation?) -> LocalizedStringKey? {
        switch confirmation {
        case nil: nil
        case .awaiting: "Waiting for your TV…"
        case .waking: "Waking your TV…"
        case .unanswered: "Your TV didn’t respond"
        }
    }

    private func statusTitle(playing: Bool) -> String {
        let target = MobilePlaybackModel.name(for: playback.target)
        if playback.seconds == nil { return "Recent on \(target)" }
        return "\(playing ? "Playing" : "Paused") on \(target)"
    }
}
