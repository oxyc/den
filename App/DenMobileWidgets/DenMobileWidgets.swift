import ActivityKit
import AppIntents
import DenKit
import SwiftUI
import WidgetKit

@main
struct DenMobileWidgetBundle: WidgetBundle {
    var body: some Widget {
        DenRemoteLiveActivity()
        DenRemoteControlWidget()
        DenOpenWidget()
    }
}

struct DenRemoteLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DenRemotePlaybackAttributes.self) { context in
            DenRemoteLockScreenView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.9))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(URL(string: "den://remote"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "play.tv.fill").foregroundStyle(Color(red: 0.78, green: 0.69, blue: 0.55))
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
                    .foregroundStyle(Color(red: 0.78, green: 0.69, blue: 0.55))
            } compactTrailing: {
                DenRemoteRemainingTime(state: context.state)
                    .monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
            }
            .widgetURL(URL(string: "den://remote"))
        }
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

struct DenRemoteControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "fi.oxy.den.remote") {
            ControlWidgetButton(action: OpenDenRemoteIntent()) {
                Label("Den Remote", systemImage: "play.tv")
            }
        }
        .displayName("Den Remote")
        .description("Open controls for the linked TV playing in Den.")
    }
}

struct DenOpenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "fi.oxy.den.open", provider: Provider()) { entry in
            Link(destination: entry.item?.url ?? URL(string: "den://remote")!) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "play.tv.fill").font(.title)
                    Text(entry.item?.title ?? "Den").font(.headline).lineLimit(2)
                    Text(entry.item?.subtitle ?? "Continue watching or control a linked TV.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if let progress = entry.item?.progress {
                        ProgressView(value: progress).tint(.white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .containerBackground(.black, for: .widget)
            .environment(\.locale, Locale(identifier:
                InterfaceLanguage(rawValue: entry.interfaceLanguage ?? "")?.localeIdentifier ?? "en-US"))
        }
        .configurationDisplayName("Den")
        .description("Continue watching and open your Den remote.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }

    private struct Entry: TimelineEntry {
        let date: Date
        let item: DenWidgetSnapshot.Item?
        let interfaceLanguage: String?
    }
    private struct Provider: TimelineProvider {
        func placeholder(in context: Context) -> Entry {
            Entry(date: .now, item: nil, interfaceLanguage: nil)
        }
        func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(entry()) }
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
            completion(Timeline(entries: [entry()], policy: .after(.now.addingTimeInterval(15 * 60))))
        }
        private func entry() -> Entry {
            guard let group = Bundle.main.object(forInfoDictionaryKey: "DenAppGroup") as? String,
                  let data = UserDefaults(suiteName: group)?.data(forKey: "widget.snapshot.v1"),
                  let snapshot = try? JSONDecoder().decode(DenWidgetSnapshot.self, from: data) else {
                return Entry(date: .now, item: nil, interfaceLanguage: nil)
            }
            return Entry(date: .now, item: snapshot.items.first,
                         interfaceLanguage: snapshot.interfaceLanguage)
        }
    }
}
