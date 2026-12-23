import ActivityKit
import AppIntents
import DenKit
import SwiftUI
import WidgetKit

/// The Personal Team build intentionally ships only the Live Activity. It has no App Group,
/// push-notification, SharePlay, or share-extension dependency, so Xcode can provision it for free.
@main
struct DenMobileLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        DenRemoteLiveActivity()
    }
}

private struct DenRemoteLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DenRemotePlaybackAttributes.self) { context in
            DenRemoteLockScreenView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.9))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "den://remote"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "play.tv.fill")
                        .foregroundStyle(denAccent)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text(context.state.title).font(.headline).lineLimit(1)
                        Text(context.state.notice(isStale: context.isStale)
                             ?? context.state.episode ?? context.state.targetName)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Button(intent: SkipDenRemotePlaybackIntent(seconds: -10)) {
                            Image(systemName: "gobackward.10")
                        }
                        Spacer()
                        Button(intent: SetDenRemotePlaybackIntent(play: !context.state.shownPlaying)) {
                            Image(systemName: context.state.shownPlaying ? "pause.fill" : "play.fill")
                                .opacity(context.state.pending == nil ? 1 : 0.5)
                        }
                        Spacer()
                        Button(intent: SkipDenRemotePlaybackIntent(seconds: 10)) {
                            Image(systemName: "goforward.10")
                        }
                    }
                    .font(.title3)
                }
            } compactLeading: {
                Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
                    .foregroundStyle(denAccent)
            } compactTrailing: {
                DenRemoteRemainingTime(state: context.state)
                    .monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
            }
            .widgetURL(URL(string: "den://remote"))
        }
    }

    private var denAccent: Color {
        Color(red: 0.78, green: 0.69, blue: 0.55)
    }
}

private struct DenRemoteLockScreenView: View {
    let state: DenRemotePlaybackAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack(spacing: 14) {
            Button(intent: SetDenRemotePlaybackIntent(play: !state.shownPlaying)) {
                Image(systemName: state.shownPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.bold()).frame(width: 42, height: 42)
                    .foregroundStyle(.white)
                    .background(Color(red: 0.64, green: 0.55, blue: 0.42), in: Circle())
                    .opacity(state.pending == nil ? 1 : 0.5)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(state.title).font(.headline).lineLimit(1)
                Text(state.notice(isStale: isStale)
                     ?? [state.episode, state.targetName].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if state.isPlaying, let interval = state.playbackInterval {
                    ProgressView(timerInterval: interval, countsDown: false).tint(.white)
                } else {
                    ProgressView(value: state.displayProgress ?? 0).tint(.white)
                }
                // Under the bar rather than beside it: a timer Text reserves the width of its widest value, which
                // as a trailing column left a quarter of the card empty and cut the bar short.
                DenRemoteRemainingTime(state: state)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
    }
}

private struct DenRemoteRemainingTime: View {
    let state: DenRemotePlaybackAttributes.ContentState

    @ViewBuilder var body: some View {
        let now = Date()
        switch state.remainingTime(now: now) {
        case .countdown(let ends):
            Text(timerInterval: now...ends, countsDown: true, showsHours: true)
        case .fixed(let remaining):
            Text(Duration.seconds(remaining), format: .time(pattern: .minuteSecond))
        case .unknown:
            Image(systemName: "tv")
        }
    }
}
