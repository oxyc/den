import DenKit
import DenLibraryClient
import SwiftUI

/// A focusable poster (native tvOS `.card` lift/parallax) that pushes the detail
/// page via `NavigationLink(value:)`. Only the **poster** is inside the card, so the
/// focus zoom lifts the artwork while the title/year sit below as plain text — no
/// background plate behind the name, and long names truncate instead of cropping.
struct PosterCard: View {
    let item: MediaItem
    let images: TMDBImage
    var width: CGFloat = 220
    /// Title line budget at rest (focus shows the full title). Default 1 — a single line with the year on the
    /// line directly below, uniform across a row (long titles truncate). A caller may pass 2 for flexible
    /// up-to-two-line wrapping, but then the year no longer aligns across a row (it sits under each title).
    var titleLines: Int = 1
    /// Continue-watching progress (0...1) shown as a bar across the poster bottom; nil = none.
    var progress: Double?
    /// Replaces the year line under the title when the row has something more specific to say ("4 of 10
    /// episodes · 3 Mar", "Mar 3 · Netflix"); nil keeps the year / arrival line.
    var caption: PosterCaption?
    /// When set, the card is a `Button` running this instead of a `NavigationLink` — used when
    /// hosted in a `FocusMemoryRow` cell, where `NavigationLink` can't reach the outer stack.
    var onSelect: (() -> Void)?
    /// When non-nil, render plain (no button) and lift from the hosting cell's focus.
    var staticFocus: Bool?
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @FocusState private var isFocused: Bool
    /// One focus truth for both paths: the hosting cell's flag when there is one, else our own state.
    private var focused: Bool { staticFocus ?? isFocused }
    /// Confirmed to have no stream (faded); unknown, checking and available draw the same card, so only this is
    /// kept. A known verdict (memo/disk) shows immediately; the LIVE resolve is dwell-gated — only a card the user
    /// rests on (~400 ms focus) probes, so a heavy browse is a trickle of `/stream` checks, not one per poster.
    /// Verdicts cached (asymmetric TTL) in StreamAvailability. A series' verdict is its checked episode's.
    @State private var noStream = false

    /// What the availability fade asks about: a film, or a series at one episode (`AppModel.availabilityEpisode`).
    /// nil asks nothing — a title not out yet, or a series with no episode out to ask about.
    private struct AvailabilityAsk: Hashable {
        let episode: EpisodeCoord?
        let focus: Bool?
    }

    private func availabilityAsk(_ releaseBadge: PosterReleaseBadge?) -> AvailabilityAsk? {
        switch item.mediaType {
        // Never probe a film that hasn't come out. The answer can only be "no sources", and the verdict is
        // written to the shared hide-list — so one dwell on an Upcoming card hides that title from every
        // discovery surface until the entry ages out.
        case .movie: releaseBadge == nil ? AvailabilityAsk(episode: nil, focus: staticFocus) : nil
        case .tv: app.availabilityEpisode(item).map { AvailabilityAsk(episode: $0, focus: staticFocus) }
        case .person: nil
        }
    }

    private func artwork(_ releaseBadge: PosterReleaseBadge?) -> some View {
        PosterImage(
            url: Self.posterURL(item, images: images, width: width, displayScale: displayScale),
            title: item.title, targetWidth: width
        )
            .frame(width: width, height: width * 1.5)
            .overlay(alignment: .topLeading) {
                // Its own view, reading this title's ratings alone: a detail open re-renders only the badge
                // whose rating landed, never the whole card (poster image included) nor other titles' badges.
                PosterRatingBadge(item: item)
                    .padding(ArtworkFocus.contentInset)
            }
            .overlay(alignment: .topTrailing) {
                if let badge = releaseBadge {
                    PosterReleaseDateBadge(badge: badge)
                        .padding(ArtworkFocus.contentInset)
                }
            }
            .overlay(alignment: .bottom) {
                // Progress is passed in explicitly (Continue Watching). Deliberately NOT read from
                // app.library here: doing so subscribes every poster to the whole library, so any
                // library change re-renders every grid app-wide (tab-switch lag / late repaint).
                if let progress {
                    ProgressView(value: progress).tint(.white).padding(ArtworkFocus.contentInset)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // Its own view for the same reason as the rating badge: only it reads the library.
                PosterStandingBadge(id: item.identifier)
                    .padding(ArtworkFocus.contentInset)
                    .padding(.bottom, progress == nil ? 0 : 14)
            }
    }

    static func posterURL(_ item: MediaItem, images: TMDBImage, width: CGFloat, displayScale: CGFloat) -> URL? {
        images.poster(
            item.posterPath,
            DenImagePipeline.posterSize(displayWidth: width, displayScale: displayScale)
        )
    }

    /// The artwork's clip shape, which is also the focus ring's.
    private var posterShape: RoundedRectangle { RoundedRectangle(cornerRadius: PosterImage.cornerRadius) }

    @ViewBuilder private func card(_ releaseBadge: PosterReleaseBadge?) -> some View {
        if let staticFocus {
            // Hosted in a FocusMemoryRow cell: the cell owns focus/selection; lift manually
            // (the native .card style isn't available on this path).
            // The shared cue (ring + lift + shadow), at the default 1.08 lift rather than the old 1.14.
            // `scaleEffect` doesn't affect layout, so a lifted poster grows over the title below it: 1.14
            // overshot by 23pt against the 10pt stack spacing, 1.08 by 13pt. Still over — the ring's bottom
            // edge lands ~3pt inside the title's line box, which `.callout` leading absorbs. Widen the
            // stack spacing to 16 (not the lift) if that ever reads badly.
            artwork(releaseBadge).artworkFocus(staticFocus, shape: posterShape)
        } else if let onSelect {
            // `lift: 1` — the native `.card` style does its own zoom; only the ring is ours.
            Button(action: onSelect) { artwork(releaseBadge).artworkFocus(isFocused, shape: posterShape, lift: 1) }
                .buttonStyle(.card)
                .focused($isFocused)
                .accessibilityIdentifier(accessibilityID)
                .accessibilityLabel(voiceOverLabel(releaseBadge))
        } else {
            NavigationLink(value: item.identifier) {
                artwork(releaseBadge).artworkFocus(isFocused, shape: posterShape, lift: 1)
            }
            .buttonStyle(.card)
            .focused($isFocused)
            .accessibilityIdentifier(accessibilityID)
            .accessibilityLabel(voiceOverLabel(releaseBadge))
        }
    }

    /// Year, or an arrival date when that is the point of the row. Future release dates are a compact badge on
    /// the artwork, where they cannot be mistaken for an ordinary year.
    ///
    /// The arrival date wins over both, because on a "Coming to Netflix" row the day it lands is the fact the
    /// row exists to state. One date treatment for all three rather than a second badge, so a strip mixing them
    /// still reads as one line of dates. The year is included only when it isn't this one — "Arrives Mar 3" is
    /// clear for a title landing in weeks and ambiguous for one landing in 2028.
    private var yearLabel: String {
        if let arrives = item.arrivesAt, arrives > Date() {
            let thisYear = Calendar.current.isDate(arrives, equalTo: Date(), toGranularity: .year)
            return "Arrives " + (thisYear
                ? arrives.formatted(.dateTime.month(.abbreviated).day())
                : arrives.formatted(.dateTime.month(.abbreviated).day().year()))
        }
        return item.year.map(String.init) ?? " "
    }

    private var accessibilityID: String { item.identifier.posterAccessibilityID }

    var body: some View {
        // Worked out once per render: the artwork's corner, VoiceOver and the availability probe all ask.
        let releaseBadge = PosterReleaseBadge.of(item)
        let ask = availabilityAsk(releaseBadge)
        VStack(alignment: .leading, spacing: 10) {
            card(releaseBadge)
                // Lowest priority: availability only DIMS an unavailable card, so it must never compete with
                // the keyboard/scrolling. A gridful of cards each resolving on the main actor was what made
                // typing in Search lag — the card shape + poster paint immediately; the dim fills in whenever.
                // Dwell-gated: a known verdict shows immediately (no fan-out), but the LIVE resolve only
                // fires for a card the user rests on (~400 ms focus), not every card scrolled past — so a
                // heavy first-time browse is a handful of `/stream` probes, not one per poster. (Non-focus
                // contexts — nil `staticFocus` — keep resolving on appear.)
                // A series asks again when the episode it checks moves on (a new episode, the next one up).
                .task(id: ask, priority: .background) {
                    guard let ask else {
                        showNoStream(false)
                        return
                    }
                    showNoStream(app.availability.cachedVerdict(item.identifier, episode: ask.episode) == false)
                    if let focus = ask.focus {
                        guard focus else { return }                        // scrolled past, not rested on
                        try? await Task.sleep(for: .milliseconds(400))     // dwell; a restart cancels this
                        guard !Task.isCancelled else { return }
                    }
                    showNoStream(await app.availability.isAvailable(item.identifier, episode: ask.episode) == false)
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.callout)
                    // 1 up to `titleLines` lines: a long title wraps to two, a short one stays on one — and
                    // the year sits on the very next line either way (no reserved second line pinning it low).
                    .lineLimit(1...titleLines)
                    .truncationMode(.tail)
                Text(caption?.text ?? yearLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width)
        // Fade the WHOLE card (poster + title) when confirmed to have no stream — but lift the floor while
        // focused. The fade covers the ring too (0.9 × 0.8 ≈ 0.72 white, not full strength), so this is
        // what keeps an unavailable card's focus legible; exempting the ring would mean moving the dim onto
        // the artwork and the title separately.
        .opacity(noStream ? (focused ? 0.8 : 0.5) : 1)
        .animation(.easeInOut, value: noStream)
        .countsRenders("PosterCard")
    }

    /// A verdict that leaves the card as it is drawn writes nothing, so resting on an available card redraws nothing.
    private func showNoStream(_ value: Bool) {
        if noStream != value { noStream = value }
    }

    private func voiceOverLabel(_ releaseBadge: PosterReleaseBadge?) -> String {
        var label = Self.voiceOverLabel(item, caption: caption, score: app.cardScore(item),
                                        releaseBadge: releaseBadge)
        if noStream { label += ", no sources available" }
        return label
    }

    /// What VoiceOver should say for a poster. Static because on every shipping surface the card is hosted
    /// in a `FocusMemoryRow`/`Grid` cell, and the CELL is the accessibility element — so the row has to
    /// supply this label (`accessibilityLabel:`), not the card. One wording, both paths. `score` is the one the
    /// badge shows (`AppModel.cardScore`), so VoiceOver never names a rating the card doesn't.
    static func voiceOverLabel(_ item: MediaItem, caption: PosterCaption? = nil,
                               score: RatingSource.CardScore?) -> String {
        voiceOverLabel(item, caption: caption, score: score, releaseBadge: PosterReleaseBadge.of(item))
    }

    private static func voiceOverLabel(_ item: MediaItem, caption: PosterCaption?, score: RatingSource.CardScore?,
                                       releaseBadge: PosterReleaseBadge?) -> String {
        var parts = [item.title]
        if let badge = releaseBadge {
            parts.append(badge.accessibilityLabel)
        } else if let year = item.year {
            parts.append(String(year))
        }
        if let spoken = caption?.spoken { parts.append(spoken) }
        if let score {
            parts.append(String(format: "%@ rated %.1f", score.source.displayName, score.value))
        }
        return parts.joined(separator: ", ")
    }
}

extension AppModel {
    /// The one score a poster shows for `item`, its badge and VoiceOver alike: the profile's enabled sources over a
    /// cached IMDb score (a detail visit fetched it) and the card's own (`RatingSource.cardScore`).
    func cardScore(_ item: MediaItem) -> RatingSource.CardScore? {
        RatingSource.cardScore(item: item, enabled: preferences.enabledRatingSources,
                               cachedIMDb: ratings(for: item.identifier)?.imdb)
    }
}

/// The line under a poster's title, and what VoiceOver says for it — the visible text is abbreviated to fit a
/// 220-point card, so the spoken form spells the dates and names out.
struct PosterCaption: Equatable {
    let text: String
    let spoken: String
}

private struct PosterReleaseDateBadge: View {
    let badge: PosterReleaseBadge

    var body: some View {
        Text(badge.text)
            .font(.caption2.bold())
            .monospacedDigit()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.black.opacity(0.72), in: Capsule())
            .accessibilityLabel(badge.accessibilityLabel)
    }
}

/// What the library says of a title, in the poster's corner: seen, on the watchlist, or being watched. Split into
/// its own view, like `PosterRatingBadge`, so a library change re-renders these small marks and not every card.
/// Den Web marks the same three (`standings` in `web/src/lib/library.ts`).
private struct PosterStandingBadge: View {
    let id: MediaIdentifier
    @Environment(AppModel.self) private var app

    var body: some View {
        if let standing {
            Image(systemName: standing.symbol)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.72), in: Circle())
                .accessibilityLabel(standing.label)
        }
    }

    /// From the off-main projection, observed for this title alone: a library change or a progress save redraws
    /// only the badges whose title it changed (reading the library's records redrew every badge on any change).
    private var standing: TitleStanding? { app.watchedProjection.standing(id) }
}

/// The corner /10 rating badge, split into its own view so a rating landing for its title (on a detail-page
/// open) re-renders only this small badge, not the enclosing `PosterCard`; `AppModel.ratings(for:)` observes
/// this title alone, so another title's rating redraws nothing here. Shows the
/// highest-priority score: cached IMDb once a detail visit has fetched it (Settings → Ratings, IMDb on),
/// else the card's own TMDB score. RT/Metacritic are %-scores, not a star badge, so cards stay IMDb-or-TMDB.
private struct PosterRatingBadge: View {
    let item: MediaItem
    @Environment(AppModel.self) private var app

    var body: some View {
        if let score = app.cardScore(item) {
            RatingBadge(score: score.value)
        }
    }
}
