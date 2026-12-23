import DenKit
import Nuke
import SwiftUI
// swiftlint:disable file_length

/// The featured "recommended" billboard at the top of Home / Movies / Series: a full-width hero that pages
/// through recommended titles (bullet pagination, no posters). The current title's trailer plays as muted
/// ambient video (reusing the detail-hero machinery), swapping only after the page has settled ~2s. Its
/// title / rating / summary and Play-Trailer + Details buttons sit bottom-left. Pages auto-advance; Play
/// Trailer expands the same player fullscreen, Details opens the title.
struct FeaturedHero: View, Equatable { // swiftlint:disable:this type_body_length
    let images: TMDBImage
    /// Loads the recommended titles for this surface (trending blend / popular movies / popular series).
    /// A throw is a failed load (a Retry is shown), distinct from an empty answer (nothing is shown).
    let load: () async throws -> [MediaItem]
    /// Identifies this billboard (home/movies/series) so its slide is remembered across navigation.
    var surfaceKey: String = "home"
    /// How many titles the billboard cycles through. Home keeps a tight 8; the Browse tabs pass a larger
    /// set so the trending carousel feels effectively endless (it already loops).
    var maxItems: Int = 8
    /// atlas's ranking for this surface, asked once a session per surface: its shared pool replaces the slides, and a
    /// member's personal ranking replaces those after the one on screen. nil: the billboard shows what `load` gives.
    var ranking: FeaturedRanking?
    /// A user-OWNED list (the Watchlist): drawn as-is, bypassing the discovery visibility gate, as `PosterRow`'s
    /// `owned` does — a title you saved shows even if you've since hidden its genre.
    var owned: Bool = false
    /// A followed series' new episode (`AppModel.newEpisodes`): its series leads the billboard as a "New episode ·
    /// S2E1" slide with Play. Home passes it; nil leaves the slides as they are.
    var newEpisode: NewEpisode?

    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    /// Root derives this from the same `Router.playRoute` binding that presents the player cover. Keeping
    /// the presentation fact as a scalar environment value matters: the billboard lives below the cover,
    /// and must react to the cover's router rather than merely consulting whichever router instance its
    /// retained view task captured when it started.
    @Environment(\.billboardBackgroundWorkAllowed) private var backgroundWorkAllowed
    /// False while another tab is selected: the billboard then holds no trailer players and no 4K backdrop.
    @Environment(\.tabOnScreen) private var tabOnScreen
    /// Reduce Motion suppresses the ambient trailer video and the self-advancing rotation (CC-11), and a
    /// manual Left/Right page change dissolves instead of sliding.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.locale) private var locale
    /// The page background this hero sits on — the fade dissolves into exactly this (see RootView), so the
    /// billboard blends into the page instead of leaving a black band on the gray (or an OLED-black) surface.
    @AppStorage("den.oledBlack") private var oledBlack = false
    private var pageBackground: Color { .denPageBackground(oled: oledBlack) }

    /// The bottom fade's stops: many samples of a smootherstep ease-in-out on the ALPHA (0→1), instead of a
    /// few linear segments. A straight linear alpha ramp reads as a banded/jaggedy diagonal; easing the
    /// curve (slow at both ends, quick through the middle) makes it dissolve smoothly into the page.
    private var fadeStops: [Gradient.Stop] {
        let n = 16
        return (0...n).map { i in
            let t = CGFloat(i) / CGFloat(n)
            let a = t * t * t * (t * (t * 6 - 15) + 10)   // smootherstep: 6t⁵−15t⁴+10t³
            return Gradient.Stop(color: pageBackground.opacity(Double(a)), location: t)
        }
    }
    @State private var items: [MediaItem] = []
    /// The profile `items` were loaded for: a tab shown again under it keeps them.
    @State private var itemsProfile: ProfileIdentity?
    @State private var reasons: [MediaIdentifier: RecommendWhy] = [:]
    @State private var index = 0
    /// The player shown for the current page: one of `trailers`, which keeps the slides either side prepared
    /// (paused) so paging starts their trailer at once.
    @State private var player: TrailerPlayerModel?
    @State private var settleTask: Task<Void, Never>?
    @State private var advanceTask: Task<Void, Never>?
    /// Which way the text slides on a page change (matches paging direction).
    @State private var slideEdge: Edge = .trailing
    /// Whether the backdrop is drawn at full size. It follows `tabOnScreen` only once a tab switch has settled
    /// (`tabSettle`): swapping the artwork and tearing down the trailer players in the same turn as the switch
    /// made leaving a tab, and arriving on one, drop frames.
    @State private var sharpBackdrop = false
    @State private var tabSettleTask: Task<Void, Never>?
    /// A failed Atlas ranking is distinct from an authoritative empty answer. Kept/fallback slides remain visible;
    /// without either, this owns the reserved hero area as one focusable recovery control.
    @State private var rankingFailure: String?
    @State private var rankingAttempt = 0
    /// Bumped by Retry only while no slide is showing: slides on screen keep their trailer and place.
    @State private var loadAttempt = 0
    /// Whether the billboard is in the viewport. Scrolled away to the rows, it neither pages nor prepares the next
    /// slide's trailer: each of those was a TMDB lookup and a reel `prepare` every few seconds for nothing on screen.
    /// A plain reference, so a scroll in and out of view redraws nothing.
    @State private var viewport = BillboardViewport()
    private static let tabSettle: Duration = .milliseconds(1500)

    static let reservedHeight: CGFloat = 1080
    /// Both loading and loaded states use this value. Kept as a function so the no-shift contract has direct
    /// geometry coverage instead of depending on a screenshot timing window.
    static func layoutHeight(itemCount: Int) -> CGFloat { reservedHeight }
    /// How far the backdrop runs above the hero — past the scroll's top inset, so the artwork sits behind
    /// the tab bar instead of starting under it.
    private static let topBleed: CGFloat = 240
    private static let advanceInterval: Duration = .seconds(15)
    /// Warm the next trailer this long before auto-advancing, so it starts near-instantly on the switch.
    private static let primeLead: Duration = .seconds(5)
    private static let settleDelay: Duration = .seconds(2)

    private var current: MediaItem? { items.indices.contains(index) ? items[index] : nil }

    /// The slides either side of the current one, whose trailers are prepared once its own is playing.
    private var neighbourIDs: [MediaIdentifier] {
        guard items.count > 1 else { return [] }
        return [items[(index + 1) % items.count].identifier, items[(index - 1 + items.count) % items.count].identifier]
    }

    // The players live on AppModel (per surface) so they survive a detail round-trip — the view's @State would be
    // lost on reappear, forcing a rebuild (cover flash) instead of a resume.
    private var trailers: FeaturedTrailers {
        if let existing = app.featuredTrailers[surfaceKey] { return existing }
        let made = FeaturedTrailers { [weak app] id in
            // A title the parental limit blocks doesn't preview here, nor is its trailer prepared.
            guard let app, await Self.mayAutoplay(id, blocks: { await app.parentalBlocks($0) }),
                  case .inline(let urls) = await app.trailers.resolve(id, tmdbKey: nil) else { return nil }
            return urls
        }
        app.featuredTrailers[surfaceKey] = made
        return made
    }

    var body: some View {
        Group {
            if items.isEmpty {
                if let rankingFailure {
                    featuredFailure(rankingFailure)
                } else {
                    Color.clear
                        .frame(maxWidth: .infinity,
                               minHeight: Self.layoutHeight(itemCount: 0),
                               maxHeight: Self.layoutHeight(itemCount: 0))
                }
            } else {
                billboard.overlay(alignment: .bottomTrailing) {
                    if let rankingFailure { featuredFailureBadge(rankingFailure) }
                }
            }
        }
        .countsRenders("FeaturedHero")
        .task(id: "\(app.activeProfile.identity.rawValue):\(loadAttempt)") {
            // Shown again (a tab switch, a title popped) it keeps its slides, place and warm neighbours: `onDisappear`
            // only stopped the clock and paused the trailer. Reloading here re-assigned all of them in the frame that
            // shows the screen. After a tab switch the trailer comes back once the switch has settled (`tabOnScreen`).
            if !items.isEmpty, itemsProfile == app.activeProfile.identity {
                if tabSettleTask == nil { scheduleTrailer(settle: .seconds(1)) }
                startAutoAdvance()
                return
            }
            let (profile, fence) = (app.activeProfile, app.activeProfile.runtime.fence)
            itemsProfile = profile.identity
            // Reuse the cached recommended set if we have one (so returning from a detail keeps the SAME
            // titles); otherwise load it once and cache it. This keeps the restored slide pointing at the
            // same movie instead of a freshly-fetched, differently-ordered set.
            if let cached = profile.featuredItems[surfaceKey], !cached.isEmpty {
                items = leadingNewEpisode(cached)
            } else {
                let outcome = await Self.loadOutcome(load)
                guard fence.isCurrent, !Task.isCancelled else { return }
                guard case .loaded(let fetched) = outcome else {
                    rankingFailure = Self.failureMessage
                    return
                }
                let loaded = Array(visible(fetched).prefix(maxItems))
                // atlas may have answered while `load` ran; its slides win.
                if items.isEmpty {
                    items = leadingNewEpisode(loaded)
                    profile.featuredItems[surfaceKey] = items
                }
            }
            if let ranking, reasons.isEmpty { reasons = ranking.kept().reasons }
            // Restore the slide we were last on for this surface (clamped) instead of resetting to the first.
            index = min(profile.featuredSlide[surfaceKey] ?? 0, max(0, items.count - 1))
            await hydrate(index)   // bare catalog items (id+poster only) → fill title/plot/backdrop
            scheduleTrailer(settle: .seconds(1))
            startAutoAdvance()
            Task { await preloadWindow(around: index) }   // warm the neighbours so the first page is instant
        }
        // Keyed on atlas's address, so the ranking asked before the dataset descriptor was read is asked again once it has.
        .task(id: "\(app.activeProfile.identity.rawValue):\(ranking?.base?.absoluteString ?? ""):\(rankingAttempt)") {
            await rank()
        }
        .onChange(of: index) { _, new in
            app.featuredSlide[surfaceKey] = new
            Task { await preloadWindow(around: new) }   // keep the slides on either side warm as you page
        }
        .onDisappear { teardown() }
        // Browsing the rows below scrolls the billboard away: its rotation stops there and starts again, from the
        // slide that was showing, once it is back in view.
        .onScrollVisibilityChange(threshold: 0.2) { visible in
            viewport.visible = visible
            if visible {
                startAutoAdvance()
            } else {
                advanceTask?.cancel()
                advanceTask = nil
            }
        }
        // A new episode found while the billboard is up leads it without snapping away from a slide the user
        // already paged to.
        .onChange(of: newEpisode) { _, _ in
            guard !items.isEmpty else { return }
            let updated = leadingNewEpisode(items)
            guard updated != items else { return }
            if index == 0 {
                items = updated
                scheduleTrailer(settle: .seconds(1))
            } else if let newEpisode {
                let series = items.first { $0.identifier == newEpisode.identifier } ?? app.newEpisodeItem(newEpisode)
                var kept = items
                let currentID = current?.identifier
                kept.removeAll { $0.identifier == newEpisode.identifier && $0.identifier != currentID }
                let newIndex = currentID.flatMap { id in kept.firstIndex { $0.identifier == id } }
                    ?? min(index, max(0, kept.count - 1))
                if currentID != newEpisode.identifier {
                    let insertAt = min(newIndex + 1, kept.count)
                    kept.insert(series, at: insertAt)
                }
                items = kept
                index = newIndex
            }
            app.activeProfile.featuredItems[surfaceKey] = items
        }
        // A trailer left running behind the player keeps decoding and streaming for a screen nobody can see.
        // Cancel the rotation task itself as the cover rises: leaving it asleep with an in-loop guard let a
        // retained task outlive the presentation boundary and continue the next trailer's prepare cycle.
        // The players are let go, not paused, as the title page's trailer is (`BillboardBackgroundWork.apply`):
        // no trailer holds a player item under the film. Coming back builds the slide's player again.
        .onChange(of: backgroundWorkAllowed) { _, allowed in
            if allowed {
                scheduleTrailer(settle: .zero)
                startAutoAdvance()
            } else {
                advanceTask?.cancel()
                advanceTask = nil
                releasePlayers()
            }
        }
        // A tab that is not on screen keeps no warm trailers: each is a live AVPlayer, and up to four tabs would hold
        // three each. Coming back builds the slide's player again from the trailer resolver's cache.
        .onChange(of: tabOnScreen, initial: true) { _, onScreen in
            tabSettleTask?.cancel()
            if !onScreen {
                trailers.pause()
                // Another tab's billboard kept paging and preparing trailers behind this one: three tabs' rotations
                // made a TMDB lookup and a reel `prepare` every few seconds.
                advanceTask?.cancel()
                advanceTask = nil
            }
            tabSettleTask = Task {
                do { try await Task.sleep(for: Self.tabSettle) } catch { return }   // switched again meanwhile
                if onScreen {
                    sharpBackdrop = true
                    if advanceTask == nil { startAutoAdvance() }
                    // Back before the players were let go: the slide's trailer carries on where it paused. After,
                    // the slide's trailer is built again; a first visit's own load is already under way.
                    if backgroundWorkAllowed, player != nil, let id = current?.identifier {
                        let window = trailers.replaceWindow(current: id, neighbours: neighbourIDs)
                        trailers.present(id, in: window)
                    } else if player == nil, settleTask == nil {
                        scheduleTrailer(settle: .zero)
                    }
                } else {
                    sharpBackdrop = false
                    releasePlayers()
                }
                tabSettleTask = nil
            }
        }
    }

    private func visible(_ items: [MediaItem]) -> [MediaItem] {
        owned ? items : app.discoveryVisible(items)
    }

    /// `items` with the new episode's series as the first slide, and no other copy of it. A series that no longer
    /// has a new episode keeps whatever place the ranking gave it.
    private func leadingNewEpisode(_ items: [MediaItem]) -> [MediaItem] {
        guard let newEpisode else { return items }
        let series = items.first { $0.identifier == newEpisode.identifier } ?? app.newEpisodeItem(newEpisode)
        return [series] + items.filter { $0.identifier != newEpisode.identifier }
    }

    /// Whether `item` is the new episode's slide.
    private func isNewEpisode(_ item: MediaItem) -> Bool { newEpisode?.identifier == item.identifier }

    /// Take atlas's answers as they arrive. The hide rules apply as they do to `load`.
    private func rank() async {
        let (profile, fence) = (app.activeProfile, app.activeProfile.runtime.fence)
        guard let ranking, let base = ranking.base, !profile.featuredRanked.contains(surfaceKey) else { return }
        rankingFailure = nil
        do {
            for try await answer in ranking.answers(from: base) {
                guard fence.isCurrent, !Task.isCancelled else { return }
                let picked = visible(answer.items)
                guard !picked.isEmpty else { continue }
                if answer.personal, !items.isEmpty {
                    // The slide on screen keeps its picture, trailer and place in the pager; only what follows changes.
                    (items, reasons) = FeaturedRanking.swappingIn((picked, answer.reasons), after: (items, reasons),
                                                                  at: index, maxItems: maxItems)
                    profile.featuredItems[surfaceKey] = items
                    Task { await preloadWindow(around: index) }
                } else {
                    show(Array(picked.prefix(maxItems)), reasons: answer.reasons, profile: profile)
                }
            }
        } catch {
            guard fence.isCurrent, !Task.isCancelled else { return }
            DenLog.shared.warning(.addon, "featured ranking unavailable: \(error)")
            rankingFailure = Self.failureMessage
            return
        }
        if fence.isCurrent, !Task.isCancelled { profile.featuredRanked.insert(surfaceKey) }
    }

    static let failureMessage = "The discovery service didn’t answer. Check your connection and try again."

    enum LoadOutcome: Equatable {
        case loaded([MediaItem])
        case failed
        case cancelled
    }

    /// Runs `load`, keeping a failure apart from an empty answer and from cancellation.
    static func loadOutcome(_ load: () async throws -> [MediaItem]) async -> LoadOutcome {
        do {
            return .loaded(try await load())
        } catch is CancellationError {
            return .cancelled
        } catch {
            DenLog.shared.warning(.services, "featured billboard load failed: \(error)")
            return Task.isCancelled ? .cancelled : .failed
        }
    }

    private func retryRanking() {
        rankingFailure = nil
        rankingAttempt &+= 1
        if items.isEmpty { loadAttempt &+= 1 }
    }

    private func featuredFailure(_ message: String) -> some View {
        Button(action: retryRanking) {
            VStack(spacing: 14) {
                Image(systemName: "wifi.exclamationmark").font(.system(size: 56)).foregroundStyle(.secondary)
                Text("Couldn’t load featured titles").font(.title3.weight(.semibold))
                Text(AppLocalization.string(message, locale: locale))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text("Retry").font(.callout.weight(.semibold)).padding(.top, 4)
            }
            .frame(maxWidth: .infinity,
                   minHeight: Self.layoutHeight(itemCount: 0),
                   maxHeight: Self.layoutHeight(itemCount: 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalization.string("Couldn’t load featured titles", locale: locale) + ". "
            + AppLocalization.string(message, locale: locale) + " "
            + AppLocalization.string("Retry", locale: locale) + ".")
        .accessibilityIdentifier("featured_retry")
    }

    private func featuredFailureBadge(_ message: String) -> some View {
        Button(action: retryRanking) {
            Label {
                Text("Retry")
            } icon: {
                Image(systemName: "wifi.exclamationmark")
            }
                .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .buttonStyle(.bordered)
        .padding(48)
        .accessibilityLabel(AppLocalization.string("Couldn’t load featured titles", locale: locale) + ". "
            + AppLocalization.string(message, locale: locale) + " "
            + AppLocalization.string("Retry", locale: locale) + ".")
        .accessibilityIdentifier("featured_retry")
    }

    /// Show the shared pool. Kept slides are only a temporary first paint: carrying their lead into this answer pins
    /// yesterday's choice ahead of what was just ranked.
    private func show(_ picked: [MediaItem], reasons pickedReasons: [MediaIdentifier: RecommendWhy], profile: ProfileSession) {
        items = leadingNewEpisode(picked)
        reasons = pickedReasons
        index = 0
        profile.featuredItems[surfaceKey] = items
        scheduleTrailer(settle: .seconds(1))
        startAutoAdvance()
        Task { await preloadWindow(around: 0) }
    }

    /// Fill in a **bare** billboard item in place — catalog addons (e.g. den-atlas "Trending Everywhere")
    /// hand us id + poster only, so the hero would show no plot/backdrop and every slide would look the
    /// same. Fetch the full record for the slide about to show (lazy, one at a time as the carousel
    /// advances) and swap it in. No-op for items that already carry a plot.
    private func hydrate(_ i: Int) async {
        guard items.indices.contains(i), items[i].overview.isEmpty else { return }
        let (profile, fence) = (app.activeProfile, app.activeProfile.runtime.fence)
        let id = items[i].identifier
        // Use the FULL detail, not `mediaItem(for:)` — the latter short-circuits to the baked poster sidecar
        // (title + poster only, zero network) which is right for cards but has no plot/backdrop/rating.
        guard let full = try? await app.discovery.detail(id).detail.asMediaItem else { return }
        guard fence.isCurrent, !Task.isCancelled else { return }
        // The carousel may have moved while the fetch was in flight — only swap if that slot is still `id`.
        guard let slot = items.firstIndex(where: { $0.identifier == id }), items[slot].overview.isEmpty else { return }
        items[slot] = full
        profile.featuredItems[surfaceKey] = items   // keep the cache hydrated for a detail round-trip
    }

    /// Hydrate slide `i` AND warm its backdrop image through Nuke's shared pipeline, so the LazyImage
    /// renders from cache the instant the slide shows — no cold network fetch on landing. Always w1280: on a 4K
    /// display it is what the slide shows while its original loads (`DetailBackdrop.placeholder`), and warming
    /// originals held a decoded 4K bitmap per upcoming slide.
    private func preload(_ i: Int) async {
        await hydrate(i)
        guard items.indices.contains(i) else { return }
        let item = items[i]
        guard let url = images.backdrop(item.backdropPath, .w1280) ?? images.poster(item.posterPath, .w500)
        else { return }
        _ = try? await ImagePipeline.shared.image(for: url)
    }

    /// Warm the current slide and both neighbours so paging either way slides the cover straight in —
    /// otherwise a first visit shows a black box, hydrates over the network, then the image loads in with a
    /// grow. Back-then-forward already felt instant (that slide was hydrated + cached); this matches it.
    private func preloadWindow(around i: Int) async {
        await preload(i)
        guard items.count > 1 else { return }
        async let next: Void = preload((i + 1) % items.count)
        async let prev: Void = preload((i - 1 + items.count) % items.count)
        _ = await (next, prev)
    }

    private var billboard: some View {
        heroContent
            .frame(maxWidth: .infinity,
                   minHeight: Self.layoutHeight(itemCount: items.count),
                   maxHeight: Self.layoutHeight(itemCount: items.count),
                   alignment: .bottomLeading)
            // Backdrop/trailer as a BACKGROUND (not a layout sibling): same edge-bleed as the detail hero,
            // but decorative — so it doesn't shrink the hero's measured height (which was letting the next
            // row ride up over it). The hero always reserves exactly `height`.
            //
            // Bottom-aligned and taller than the hero, so the artwork runs up behind the tab bar. That bleed
            // used to come for free from a bug: an aspect-fill image reports the size that COVERS its frame,
            // so a 16:9 backdrop in a 660pt box was really 1080pt tall and spilled over the top. Fixing the
            // sizing (it was pushing whole pages off-screen on titles with no backdrop) took the bleed with
            // it, so it's stated explicitly now rather than being a side effect.
            .background(alignment: .bottom) {
                backdrop
                    .frame(height: Self.reservedHeight + Self.topBleed)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            }
            // A section so descending from the tab bar lands on the hero's buttons before the rows below.
            .focusSection()
    }

    @ViewBuilder
    private var heroContent: some View {
        if let current {
            VStack(alignment: .leading, spacing: 14) {
                // The text slides as one page. The Details button and the dots stay put: a button inside the
                // sliding page was a new view on every page, so focus had to move to it and its glass was rebuilt
                // and redrawn on every frame of the slide.
                VStack(alignment: .leading, spacing: 14) {
                    if let newEpisode, isNewEpisode(current) {
                        Label("New episode · \(newEpisode.code)", systemImage: "sparkles.tv")
                            .font(.headline)
                            .accessibilityIdentifier("featured_new_episode")
                    }
                    Text(current.title).font(.largeTitle.bold()).lineLimit(1).accessibilityAddTraits(.isHeader)
                    metaLine(current)
                    if let explanation = reasons[current.identifier]?.explanation {
                        Label(explanation, systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85)).accessibilityIdentifier("featured_why")
                    }
                    if !current.overview.isEmpty {
                        Text(current.overview)
                            .font(.body).foregroundStyle(.secondary)
                            .lineLimit(3)
                            .frame(maxWidth: 900, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: 900, alignment: .leading)
                .id(current.identifier)
                .transition(reduceMotion ? .opacity : .push(from: slideEdge))
                // The slide pushes in with whatever the item has now (bare = title + type); rating/year/plot
                // arrive a beat later from hydration (same slide id → no push). Ease those in-place changes
                // so they fade in instead of snapping.
                .animation(.easeInOut(duration: 0.3), value: current)
                buttons(current)
                if items.count > 1 { dots }
                // atlas ranks these slides with the service charts it builds from JustWatch and Movie of the
                // Night, so a ranked billboard credits both — once, under its pager.
                if ranking != nil {
                    JustWatchCredit(withMovieOfTheNight: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .bottomLeading)
            .padding(.horizontal, 60)
            .padding(.bottom, 400)
            // Legibility comes from the scrim; a whisper of shadow for the brightest frames.
            .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
        }
    }

    private var backdrop: some View {
        ZStack {
            // Solid base filling the whole hero — a still-loading slide reads as clean black (down to the
            // fade), never a floating 16:9 box with the page showing above/below.
            Color.black
            // Slide the still backdrop with the text on a page change; the trailer (torn down per page)
            // fades in afterwards over the settled backdrop. The scrim stays put over the top.
            let size = DenImagePipeline.billboardBackdropSize(displayScale: displayScale, onScreen: sharpBackdrop)
            let warmed = images.backdrop(current?.backdropPath, .w1280)
            DetailBackdrop(url: images.backdrop(current?.backdropPath, size)
                            ?? images.poster(current?.posterPath, .w500),
                           isPortraitFallback: warmed == nil,
                           hero: sharpBackdrop, placeholder: warmed)
                .id(current?.identifier)
                .transition(reduceMotion ? .opacity : .push(from: slideEdge))
            if let player {
                AmbientTrailer(model: player)
            }
            HeroScrim()
        }
        // Dissolve the hero's bottom edge into the page rather than stamping the scrim's pure black onto it:
        // fading the whole backdrop (still + trailer + scrim) to clear lets the app's REAL background show
        // through — OLED pure-black when that option is on, the tvOS default otherwise — so the billboard
        // blends into whatever's behind it instead of a black band on a non-black page.
        // A generous, EASED fade to the PAGE background at the bottom — painting over the image (not masking
        // it to transparent, which showed the darkened image as a gray dissolve). Fading to the exact page
        // colour means no band where the hero meets the page, on gray or OLED-black alike.
        .overlay(alignment: .bottom) {
            LinearGradient(stops: fadeStops, startPoint: .top, endPoint: .bottom)
                .frame(height: Self.reservedHeight * 0.55)
                .allowsHitTesting(false)
        }
    }

    private func metaLine(_ item: MediaItem) -> some View {
        HStack(spacing: 10) {
            // The billboard carries TMDB data only — gated on the TMDB rating source (Settings → Ratings).
            if item.ratingSource == .tmdb, app.preferences.isRatingSourceEnabled(.tmdb) {
                RatingBadge(score: item.voteAverage, plain: true)
            }
            // Primary genre after the type (year · Movie · Action). genreIDs come from TMDB (first = main).
            let genre = item.genreIDs.first.flatMap { GenreCatalog.name($0, item.mediaType) }
            let parts = [item.year.map(String.init), item.mediaType.displayName, genre].compactMap { $0 }
            ForEach(parts, id: \.self) { part in
                Text("·").accessibilityHidden(true)
                Text(part)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private func buttons(_ item: MediaItem) -> some View {
        // The new episode's slide adds Play before Details: Left from Play and Right from Details page, and the
        // focus engine moves between the two.
        HStack(spacing: 24) {
            if let newEpisode, isNewEpisode(item) {
                playButton(newEpisode)
            }
            detailsButton(item, leftPages: !isNewEpisode(item))
        }
    }

    /// Plays the new episode as a remote play would: its sources were just found, so they answer from the cache.
    private func playButton(_ newEpisode: NewEpisode) -> some View {
        Button {
            advanceTask?.cancel()
            advanceTask = nil
            let push = PlayPush(tmdbId: newEpisode.series.rawValue, mediaType: .tv, title: newEpisode.title,
                                season: newEpisode.season, episode: newEpisode.episode)
            Task {
                guard let route = await app.remotePlayRoute(for: push) else {
                    DenLog.shared.warning(.player, "new episode \(newEpisode.code): no source to play")
                    router.push(newEpisode.identifier)
                    return
                }
                router.play(route)
            }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        .accessibilityIdentifier("featured_play_new_episode")
        .padding(.vertical, 22)
        .onMoveCommand { direction in
            if direction == .left { page(-1) }
        }
    }

    private func detailsButton(_ item: MediaItem, leftPages: Bool) -> some View {
        // Up/Down is left to the focus engine (exit up to the tab bar / down to the rows).
        Button {
            // Stop auto-advancing so we come back to THIS slide, not wherever it would have rotated to.
            advanceTask?.cancel()
            advanceTask = nil
            // Continue this trailer on the detail page from where it's at now (URL + playhead handoff).
            if let player, current?.identifier == item.identifier {
                app.trailerHandoff.offer(id: item.identifier, url: player.url, at: player.currentSeconds)
            }
            router.push(item)
        } label: {
            Label("Details", systemImage: "info.circle")
        }
        .accessibilityIdentifier("featured_details").accessibilityValue(item.title)   // "Details, <slide title>"
        .padding(.vertical, 22)
        .onMoveCommand { direction in
            switch direction {
            case .left where leftPages: page(-1)
            case .right: page(1)
            default: break
            }
        }
    }

    /// Page the billboard by hand (Left/Right). Any manual paging stops the auto-advance — from here it's
    /// yours to drive.
    private func page(_ delta: Int) {
        guard items.count > 1 else { return }
        advanceTask?.cancel()
        advanceTask = nil
        slideEdge = delta > 0 ? .trailing : .leading
        withAnimation(.easeInOut(duration: 0.4)) {
            index = (index + delta + items.count) % items.count
        }
        // The landed slide is already hydrated + image-warm from the neighbour preload; onChange(index)
        // now warms the next pair. scheduleTrailer picks up the (still) resolving trailer.
        scheduleTrailerAfterSlide(settle: Self.settleDelay)
    }

    /// Windowed page dots (iOS page-control style): at most `window` bullets, sliding to keep the current
    /// one in view, with the edge bullets shrunk when there's more beyond the window. So a 40-title
    /// carousel still shows a compact, meaningful pager instead of a 40-bullet bar.
    private var dots: some View {
        let window = 9
        let count = items.count
        let start = count <= window ? 0 : min(max(index - window / 2, 0), count - window)
        let end = min(start + window, count)
        return HStack(spacing: 10) {
            ForEach(start..<end, id: \.self) { i in
                // An edge bullet with more slides beyond it shrinks to hint the set continues.
                let isEdge = (i == start && start > 0) || (i == end - 1 && end < count)
                Circle()
                    .fill(i == index ? Color.white : Color.white.opacity(0.35))
                    .frame(width: isEdge ? 5 : 8, height: isEdge ? 5 : 8)
            }
        }
        .padding(.top, 8)
        .animation(.easeInOut(duration: 0.3), value: index)
    }

    /// On a page change, PAUSE the outgoing player (it stays prepared while it is a neighbour). If the new page's
    /// trailer is already prepared, start it instantly; otherwise load it after the page rests (~2s) so fast paging
    /// doesn't thrash. The backdrop shows while a new one resolves.
    private func scheduleTrailer(settle: Duration) {
        settleTask?.cancel()
        trailers.pause()   // the outgoing slide's trailer, and any neighbour still being prepared for it
        // No autoplaying trailer under Reduce Motion (CC-11) — the still backdrop stays.
        guard let item = current, app.preferences.autoplayTrailers, !reduceMotion,
              backgroundWorkAllowed else { player = nil; return }
        let id = item.identifier
        let (trailers, neighbours) = (trailers, neighbourIDs)
        let window = trailers.replaceWindow(current: id, neighbours: neighbours)
        // A prepared player starts at once only while no parental limit could apply to the title.
        if let ready = trailers.prepared[id], !app.parentalControls.needsCheck(id) {
            player = ready
            trailers.present(id, in: window)
            return
        }
        player = nil
        settleTask = Task { @MainActor in
            if settle > .zero { try? await Task.sleep(for: settle) }
            guard !Task.isCancelled else { return }
            // A title the parental limit blocks doesn't preview here; the still backdrop stays.
            guard await Self.mayAutoplay(id, blocks: { await app.parentalBlocks($0) }), !Task.isCancelled else { return }
            guard let model = await trailers.load(id, in: window), !Task.isCancelled else { return }
            player = model
            trailers.present(id, in: window)
        }
    }

    /// Keep the slide frame to the text/backdrop state change. AVPlayer pause/presentation and any player-layer
    /// construction begin only after the 400 ms slide animation has committed.
    private func scheduleTrailerAfterSlide(settle: Duration) {
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            scheduleTrailer(settle: settle)
        }
    }

    /// Whether the billboard may autoplay this title's trailer: not while the parental limit blocks it, which
    /// includes a title whose ratings couldn't be checked under a limit (`AppModel.parentalBlocks`).
    static func mayAutoplay(_ id: MediaIdentifier, blocks: (MediaIdentifier) async -> Bool) async -> Bool {
        !(await blocks(id))
    }

    private func startAutoAdvance() {
        advanceTask?.cancel()
        // Don't self-advance the billboard under Reduce Motion (CC-11) — the user pages it by hand.
        guard items.count > 1, !reduceMotion, backgroundWorkAllowed, tabOnScreen, viewport.visible else { return }
        advanceTask = Task { @MainActor in
            while !Task.isCancelled {
                // Hold the current page, then — a few seconds before advancing — warm the NEXT trailer's
                // resolution (the trailer-service prewarms its download) so it starts fast on the switch.
                try? await Task.sleep(for: Self.advanceInterval - Self.primeLead)
                guard !Task.isCancelled, items.count > 1 else { continue }
                // The task is cancelled when the player cover rises. Keep the guard as the final boundary
                // before any hydration, trailer resolution or `/prepare` warm-up in case presentation and
                // the timer wake on the same main-actor turn.
                let next = (index + 1) % items.count
                let prepared = await BillboardBackgroundWork.performIfAllowed(backgroundWorkAllowed) {
                    await preload(next)   // fill the next slide's plot/backdrop AND warm its image before it shows
                    guard !Task.isCancelled, backgroundWorkAllowed else { return }
                    await app.prewarmTrailer(items[next].identifier)
                }
                guard prepared else { continue }
                try? await Task.sleep(for: Self.primeLead)
                guard !Task.isCancelled, backgroundWorkAllowed else { continue }
                slideEdge = .trailing
                withAnimation(.easeInOut(duration: 0.4)) { index = next }
                scheduleTrailerAfterSlide(settle: .zero)
            }
        }
    }

    /// Tear down every trailer player of this surface, the one on screen included.
    private func releasePlayers() {
        settleTask?.cancel()
        settleTask = nil
        player = nil
        trailers.release()
    }

    /// Its screen's `body` builds a new billboard on every pass, with a new `load` closure and ranking. `load` is
    /// read once, by the first visit's task, and a screen gives each source its own `.id`; the ranking is the
    /// surface's whichever value carries it. So a screen redrawing (a row arriving, Continue Watching landing)
    /// leaves the billboard alone, and what the billboard reads itself still redraws it.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.images == rhs.images && lhs.surfaceKey == rhs.surfaceKey && lhs.maxItems == rhs.maxItems
            && lhs.owned == rhs.owned && lhs.ranking?.surface == rhs.ranking?.surface
            && lhs.ranking?.service == rhs.ranking?.service && lhs.newEpisode == rhs.newEpisode
    }

    private func teardown() {
        settleTask?.cancel()
        settleTask = nil
        advanceTask?.cancel()
        // Keep the players alive on AppModel (just paused) so returning here resumes the trailer where it was
        // instead of rebuilding it. There are at most three, cleared on next launch.
        trailers.pause()
    }
}

/// Whether a billboard is in its scroll view's viewport, as `onScrollVisibilityChange` last said.
@MainActor
private final class BillboardViewport {
    var visible = true
}
