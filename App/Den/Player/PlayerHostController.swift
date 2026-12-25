import AVKit
import AetherEngine
import Combine
import DenKit
import SwiftUI
import UIKit
// The native player host and its route-specific state form one UIKit presentation boundary.
// swiftlint:disable file_length
/// Native tvOS player chrome driven by AetherEngine — the integration Sodalite uses. An
/// `AVPlayerViewController` provides the standard Apple TV transport (touch-surface scrub,
/// play/pause, ±10s skip, info panel); we feed it `engine.currentAVPlayer` and mount the
/// engine's own render view in `contentOverlayView` for software-decoded content. This
/// replaces the custom SwiftUI transport, whose discrete left/right scrub trapped focus.
@MainActor
// swiftlint:disable:next type_body_length
final class PlayerHostController: AVPlayerViewController, @preconcurrency AVPlayerViewControllerDelegate {
    let engine: AetherEngine
    private(set) var locale: Locale
    let systemPlaybackOwner: DenSystemPlaybackOwner
    /// Render surface for FFmpeg/VideoToolbox-decoded content (mounted behind the controls).
    private let aetherView = AetherPlayerView()
    private var aetherViewMounted = false
    var subscriptions = Set<AnyCancellable>()
    var pictureInPictureFailureAlert: UIAlertController?
    var pictureInPictureFailureNotice: DenPiPFailureNotice?
    var pictureInPictureFailureNoticeState = DenPiPFailureNoticeState()
    var nativePictureInPictureAuthority = DenNativePictureInPictureAuthority()
    private let onExit: () -> Void
    let playTraceID: String
    /// Title / episode / language metadata for the Info panel + audio auto-pick. Mutable so the
    /// async episode-metadata fetch can update the episode name/date after playback starts. Internal, not
    /// private: the auto-pick reads the preferred languages from it (see `PlayerHostController+AutoPick`).
    var meta: PlayerMeta
    private var currentStreamLabel: String?
    /// One-shot: auto-select the preferred audio / subtitle language once tracks are enumerated.
    var didAutoPickAudio = false
    var didAutoPickSubtitle = false
    /// The download on screen was the automatic pick, not the viewer's: own tracks that enumerate later may
    /// replace it (`reconsiderAutomaticSidecar`).
    var autoPickedSidecar = false
    /// Own tracks enumerated since that pick; reviewed once the engine plays (a re-demux enumerates mid-reload).
    var automaticSidecarNeedsReview = false
    /// When the current verification window started — see `verifyAutoSidecar`/`sidecarVerifyAction`.
    var autoSidecarAppliedAt: Date?
    /// Strict candidates, then sparse last-resort forms — only before `sidecarEverProducedCues`.
    var sidecarFallbacks: [PlayerHost.ExternalSub] = []
    var sparseSidecarFallbacks: [PlayerHost.ExternalSub] = []
    // Has the CURRENT pick shown a cue yet / cost one same-file reload / which URL is it on (a
    // same-file reload targets THIS, never a recomputed stale one)? See `verifyAutoSidecar`.
    var sidecarEverProducedCues = false
    var sidecarReloadAttempted = false
    var currentSidecarURL: URL?
    var unavailableExternalSubtitleURLs: Set<URL> = []
    /// How long a sidecar gets to produce its first cue before it's treated as failed. Generous: it's an
    /// HTTP fetch plus a decode, and a false fallback would swap out a subtitle that was about to appear.
    static let sidecarVerifyDelay: TimeInterval = 6
    /// The selectable streams (dead ones already filtered out) + which is playing, and the
    /// callback that switches `PlayerModel` to a chosen candidate.
    var streams: [PlayerHost.Stream] = []
    private(set) var currentStreamID: Int = 0
    var neutralTracks: HearthPlaybackTracks?
    var onSelectNeutralAudio: ((String) -> Void)?
    var onSelectNeutralSubtitle: ((String?) -> Void)?
    var onNeutralEngineTracksUpdated: (() -> Void)?
    /// Opens the full-screen stream picker (a cover, not a rounded sheet, so its rows don't clip).
    let onShowStreams: (() -> Void)?
    /// One-click switch to a smaller release when the current stream can't keep up with the connection.
    var smallerStreamTitle: String?
    var onSwitchToSmallerStream: (() -> Void)?
    /// Dismisses the player and opens the title's detail page (shown in the Info panel).
    private let onShowDetails: (() -> Void)?
    // Current manual selections, mirrored into the native menu's checkmarks. (The software
    // decode path's AVPlayer carries no media-selection groups, so the engine owns this.)
    var selectedAudioID: Int?
    /// The audio language (canonical) the viewer is hearing this session, by their pick or the auto-pick.
    /// Survives reloads and source switches, so either one plays on in the same language when the file has it.
    var keptAudioLanguage: String?
    /// Invoked when `keptAudioLanguage` changes, so the model can open the next load on it.
    var onAudioLanguageChange: ((String?) -> Void)?
    /// Invoked with the source index when its audio is only in a language nobody asked for (`ForeignAudioWatch`).
    var onForeignOnlyAudio: ((TrackAutoPick.ForeignOnlyAudio, Int) -> Void)?
    var foreignAudioWatch = ForeignAudioWatch()
    enum SubtitleChoice: Equatable { case off, embedded(Int), external(String) }
    /// AVKit's reliable native rendition is fixed before Aether starts. A manual change is immediate in Den,
    /// but the newly chosen language cannot be promised in PiP/AirPlay until a following source load.
    var subtitleSelectionChangedAfterLoad = false
    var subtitleChoice: SubtitleChoice = .off {
        didSet {
            if oldValue != subtitleChoice { resetSubtitlePresentationTrace() }
        }
    }
    /// External (addon, e.g. OpenSubtitles) subtitles offered alongside the embedded tracks.
    var externalSubtitles: [PlayerHost.ExternalSub] = []
    /// Whether the addon lookup for the CURRENT source has finished (empty or failed included), so an
    /// explicit language with no match yet knows it is waiting for nothing. Cleared on every source switch.
    var externalInventorySettled = false
    /// Invoked just before the transport moves the playhead. Every seek the viewer can actually perform
    /// goes engine-direct from here, so without this the model's seek guards — the "ignore the buffer
    /// drain a scrub causes" rule and the frozen-playhead watchdog — were wired to a timestamp nothing set.
    var onSeek: ((Double) -> Void)?
    /// Restart the current source from its first frame by reloading it (see `playbackMenuItems`).
    var onPlayFromStart: (() -> Void)?
    /// Manual A/V re-sync is model-owned so failure, retry, overlap and player replacement share one authority.
    var onAVResync: (() -> Void)?
    /// Subtitle-language allow-list (canonical codes); empty = show every language.
    var allowedSubtitleLanguages: Set<String> = []
    /// Max subtitle rows per language in the picker (0 = all).
    var maxSubtitlesPerLanguage: Int = 3
    /// Exactly one controller-owned resync may publish. The task is cancelled eagerly on every authority
    /// change; the request identity still fences a transport that ignores cancellation and answers late.
    var onResync: ((PlayerHost.SubtitleResyncRequest) async -> PlayerHost.SubtitleResyncOutcome)?
    var onResyncStarted: ((PlayerHost.SubtitleResyncRequest) -> Void)?
    var onResyncPublished: ((PlayerHost.SubtitleResyncRequest, PlayerHost.SubtitleResyncOutcome) -> Void)?
    let subtitleResyncSessionID = UUID()
    var subtitleResyncSource: PlayerHost.SubtitleResyncSource?
    var subtitleResyncSourceGeneration: UInt64 = 0
    var subtitleResyncSequence: UInt64 = 0
    var subtitleResyncTask: Task<Void, Never>?
    var subtitleResyncRequest: PlayerHost.SubtitleResyncRequest?
    var subtitleResyncSessionIsActive = true
    /// Invoked when the user manually picks a subtitle in the menu — the chosen track's language, or
    /// nil for "Off". The app persists it as the preferred subtitle language so the choice is
    /// remembered on the next play / resume (the auto-pick then re-applies it). NOT fired by the
    /// automatic preferred-language pick, so it only ever records a deliberate user choice.
    var onSubtitleLanguageChange: ((String?) -> Void)?
    /// Invoked when the user picks "Next Episode" from the transport bar. nil (a movie, or a finale with
    /// no next) hides that item; "Play from Start" is always present.
    var onNextEpisode: (() -> Void)? { didSet { refreshTrackMenu() } }
    /// Toggles playback for the remote's dedicated Play/Pause button — routed through `PlayerModel` rather
    /// than the player here, so the transport, the state and the tracker scrobble stay in step.
    var onTogglePlayPause: (() -> Void)?
    /// An explicit pause that AVKit applied directly to its AVPlayer (iPhone Remote / HDMI-CEC), without
    /// producing a `UIPress` for Den. This is an idempotent pause, deliberately not a toggle.
    var onExternalPause: (() -> Void)?
    /// Any remote press reaching the player, so the "Still watching?" streak knows someone is there.
    var onRemoteInput: (() -> Void)?
    /// PiP lifecycle is reflected into SwiftUI so leaving the foreground does not pause a live PiP session.
    var onPictureInPictureChange: ((Bool) -> Void)?
    var onRestorePictureInPicture: (() -> Void)?
    var onStartSharePlay: (() -> Void)? { didSet { refreshTrackMenu() } }
    var nativeRateChangeSubscription: AnyCancellable?
    /// Correlation only: UIKit does not identify a physical remote, and proximity does not prove causation.
    var lastRemotePressUptime: TimeInterval?
    var lastRemotePressKinds = "none"
    var consumedSkipSelect = false

    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        // AVPlayerViewController may ask during its own initializer, before Den's stored overlay exists.
        // A loaded view proves initialization has completed and the overlay is safe to inspect.
        guard isViewLoaded, skipOverlay.isPresented else { return super.preferredFocusEnvironments }
        return [skipOverlay.focusTarget]
    }

    /// The Siri Remote's **Play/Pause** button. AVKit stopped acting on it (only the touch-surface click
    /// toggled playback), so take the press here and drive the host's transport on every decode path.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        recordRemotePressEntry(presses)
        var presses = presses
        if consumeSkipSelectionBegan(in: &presses) { return }
        if nativeTransportMissing, !showsPlaybackControls { revealTransportBriefly() }
        cancelAutoSkipIfViewerEngaged(with: presses)
        let (ours, rest) = splitRemotePresses(handleSubtitleTimingPressesBegan(presses))
        if !ours.isEmpty { onTogglePlayPause?() }
        // Left/right seek only on the software path: on the native one AVKit already owns them.
        if nativeTransportMissing, let step = Self.seekStep(for: rest) {
            seekSoftware(by: step)
            return
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    /// Swallow the matching release too, so AVKit never acts on the tail of a press Den handled.
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let presses = consumeSkipSelectionEnd(in: presses)
        let rest = splitRemotePresses(handleSubtitleTimingPressesEnded(presses)).rest
        if Self.seekStep(for: rest) != nil { endCECScanFallback() }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = splitRemotePresses(handleSubtitleTimingPressesChanged(presses)).rest
        if !rest.isEmpty {
            super.pressesChanged(rest, with: event)
            offerCECScanFallback(for: rest)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let presses = consumeSkipSelectionEnd(in: presses)
        let rest = splitRemotePresses(handleSubtitleTimingPressesCancelled(presses)).rest
        if Self.seekStep(for: rest) != nil { endCECScanFallback() }
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    // AetherEngine publishes text subtitle cues for the app to draw (it doesn't burn them into
    // the picture), so we render the active cue ourselves over the video.
    // Internal, not private: subtitle rendering lives in PlayerHostController+Subtitles.
    /// A bitmap cue (PGS / DVB / DVD / XSUB), already decoded by the engine. `position` is normalised
    /// [0,1] against the SOURCE frame, so it is multiplied by the on-screen video rect to place it.
    struct ImageCaption { let image: CGImage; let position: CGRect; let start: Double; let end: Double }
    let subtitleLabel = UILabel()
    /// The system caption style's window, behind the text block (see `setUpSubtitleWindow`).
    let subtitleWindow = UIView()
    /// Bitmap subtitles are a picture of text, so they are placed where the author put them rather than
    /// pinned to the bottom like a text cue — a PGS track positions signs and dialogue differently.
    let subtitleImageView = UIImageView()
    var imageCaptions: [ImageCaption] = []
    /// What the subtitle traces have already said, so each reports once per track rather than per cue.
    var subtitleTrace = SubtitleTrace()
    /// Resolved once and refreshed on the caption-settings notification, rather than re-read per cue.
    var captionStyle = CaptionAppearance.current()
    var captions: [Caption] = []
    /// The captions the label is showing and their joined text. The 30 Hz tick redraws only when these
    /// change; nil forces the next tick to redraw (a caption-style change).
    var drawnCaptions: [Caption]? = []
    var drawnCaptionText = ""
    /// How many times the label has been redrawn, so tests can hold the tick to one render per change.
    var captionRenders = 0
    var captionSettingsObservation: CaptionSettingsObservation?
    private let captionSettingsCenter: NotificationCenter
    private let captionSettingsName: Notification.Name
    private var subtitleTimer: Timer?
    /// Track counts at the last menu build — the engine enumerates tracks asynchronously after
    /// load (often after the last state change), so we rebuild the menu when they change.
    /// True while the engine renders in software and publishes no AVPlayer. AVKit then has nothing to
    /// describe and covers the picture with its own spinner, so the transport is kept hidden until asked
    /// for — see `revealTransportBriefly`.
    var nativeTransportMissing = false
    /// Den's own transport for the software path — AVKit can't build one without an `AVPlayer` (VX-15).
    let softwareTransport = SoftwareTransportView()
    /// How far a single left/right press seeks. Matches AVKit's own step on the native route, so the two paths
    /// don't feel like different players. Native playback is left entirely to AVKit.
    static let softwareSeekStep: Double = 10
    var transportHideTask: Task<Void, Never>?
    /// Active only when a CEC arrow hold failed to make AVKit enter its own I-frame scan mode.
    var cecScanDirection: Float?
    var cecScanPlayer: AVPlayer?
    var cecScanRestoreRate: Float = 1
    var wasPausedForTransport = false
    var loggedItemTiming = false
    var itemSeenAt: Date?
    var lastAudioCount = -1
    var lastSubtitleCount = -1
    /// What the transport-bar menu was last built from. `refreshTrackMenu` is called from several places
    /// (an engine state publisher that re-emits on every assignment, SwiftUI re-applying closures), so
    /// it skips the rebuild unless these inputs differ. Cleared by tests that need a forced rebuild.
    var builtTrackMenuInputs: TrackMenuInputs?
    /// See `refreshTrackInventory`.
    var trackWatchStartedAt: Date?
    var didRedemuxForEmptyTracks = false
    /// One compact skip prompt. Kept separate from the already-large host controller so presentation and
    /// player plumbing stay independently understandable.
    let skipOverlay = SkipOverlay(frame: .zero)
    var subtitleDelay: Double = 0
    var subtitleResyncOffset: Double = 0
    var subtitleTimingOffset: Double { subtitleResyncOffset + subtitleDelay }
    var subtitleTimingState = SubtitleTimingState()

    init(engine: AetherEngine, meta: PlayerMeta, locale: Locale = .current,
         onShowStreams: (() -> Void)?,
         onShowDetails: (() -> Void)?,
         onExit: @escaping () -> Void,
         playTraceID: String = "untracked",
         captionSettingsCenter: NotificationCenter = .default,
         captionSettingsName: Notification.Name = CaptionAppearance.settingsChanged) {
        self.engine = engine
        self.locale = locale
        systemPlaybackOwner = DenSystemPlaybackOwner(engine: engine, includesNativeRoute: false)
        self.meta = meta
        self.onShowStreams = onShowStreams
        self.onShowDetails = onShowDetails
        self.onExit = onExit
        self.playTraceID = playTraceID
        self.captionSettingsCenter = captionSettingsCenter
        self.captionSettingsName = captionSettingsName
        super.init(nibName: nil, bundle: nil)
        // Decided before the view loads: `loadView` builds AVKit's whole controls controller when the
        // transport is on, and an engine that has no player yet (every open) then hides it again at once —
        // building and tearing down a controller inside the opening frame for nothing. The player's arrival
        // turns it on (`setNativeTransportMissing`).
        showsPlaybackControls = engine.currentAVPlayer != nil
        DenLog.shared.notice(.player, "play[\(playTraceID)] PlayerHostController initialized")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Applies profile changes through the controller that owns the private locale setter.
    func setLocale(_ locale: Locale) {
        guard locale.identifier != self.locale.identifier else { return }
        self.locale = locale
        refreshLocaleDependentUI()
    }

    // The native player, current SharePlay follower, system-playback owner and track observers must
    // subscribe together so a route replacement cannot publish between owners.
    // swiftlint:disable:next function_body_length
    override func viewDidLoad() {
        super.viewDidLoad()
        DenLog.shared.notice(.player, "play[\(playTraceID)] PlayerHostController viewDidLoad")
        allowsPictureInPicturePlayback = false
        delegate = self
        refreshTrackMenu()   // seed the transport bar (Play from Start now; tracks + Next Episode fill in later)

        // A "Series details" button in the native Info panel (swipe-down).
        if let onShowDetails {
            infoViewActions = [UIAction(title: "Series details", image: UIImage(systemName: "info.circle")) { _ in
                onShowDetails()
            }]
        }

        // The native transport drives the engine's AVPlayer. AetherEngine swaps this player as
        // it changes decode path (nil while it renders through its own software pipeline).
        engine.$currentAVPlayer
            .receive(on: DispatchQueue.main)
            .sink { [weak self] avPlayer in
                self?.replaceNativePictureInPicturePlayer(avPlayer)
                self?.player = avPlayer
                self?.allowsPictureInPicturePlayback = avPlayer != nil
                self?.observeExternalPause(on: avPlayer)
                self?.loggedItemTiming = false   // a new player is a new item to characterise
                self?.itemSeenAt = nil
                self?.setNativeTransportMissing(avPlayer == nil)
                self?.refreshTrackMenu()
                self?.refreshMetadata()
            }
            .store(in: &subscriptions)
        DenSharePlayCenter.shared
            .follow(engine.$currentAVPlayer.receive(on: DispatchQueue.main).eraseToAnyPublisher())
            .store(in: &subscriptions)
        observeSystemPlayback()
        observeItemAndAudioTracks()

        // Mount the engine's render view only for the software/aether decode paths; for the
        // native path the AVPlayer renders directly and the overlay must stay off.
        engine.$playbackBackend
            .receive(on: DispatchQueue.main)
            .sink { [weak self] backend in
                switch backend {
                case .software, .aether: self?.mountAetherView()
                default: self?.unmountAetherView()
                }
            }
            .store(in: &subscriptions)

        // Tracks appear once the engine has opened the media; rebuild the native audio/subtitle
        // menu on each state change so it's populated by the time playback starts.
        engine.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshTrackMenu()
                self?.autoPickAudioIfNeeded()
                self?.scheduleForeignAudioCheck()
            }
            .store(in: &subscriptions)

        setUpSubtitleLabel()
        // Both bodies are rendered: the engine decodes bitmap codecs (PGS / DVB / DVD / XSUB) and hands
        // over a finished image, so dropping them — as this did — silently lost the only subtitles most
        // Blu-ray remuxes carry.
        engine.$subtitleCues
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cues in self?.applySubtitleCues(cues) }
            .store(in: &subscriptions)
        startSubtitleTimer()
    }

    private func observeItemAndAudioTracks() {
        // The engine swaps items inside the same player (audio-track reloads, in-place swaps), and the Info
        // panel's metadata lives on the item, so a new item gets it too.
        engine.$currentAVPlayerItem
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMetadata() }
            .store(in: &subscriptions)
        // The audio auto-pick is a function of the state, the track list and `meta`; it runs when one of
        // them changes (here, the state sink in `viewDidLoad`, `setMeta`) rather than on every subtitle tick,
        // where a file with no matching track re-read the engine's published state 30 times a second
        // forever. The list is watched as a whole, not by count, so one that fills in its languages late is
        // seen too.
        engine.$audioTracks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.autoPickAudioIfNeeded()
                self?.scheduleForeignAudioCheck()
            }
            .store(in: &subscriptions)
        engine.$activeAudioTrackIndex
            .receive(on: DispatchQueue.main)
            .sink { [weak self] index in self?.audioTrackReported(index) }
            .store(in: &subscriptions)
    }

    /// The visible cue changes continuously with the playhead, not only when the cue list updates, so
    /// re-evaluate against the clock at 30 Hz (a 100 ms read can show a cue up to that late). Idempotent —
    /// `viewWillDisappear` tears the timer down when a cover (the stream picker) covers us, and
    /// `viewWillAppear` restarts it, so subtitles don't freeze after opening the picker once.
    private func startSubtitleTimer() {
        subtitleTimer?.invalidate()
        subtitleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startSubtitleTimer()   // restart after a cover (stream picker) dismissed us and tore the timer down
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentPendingPictureInPictureFailureNotice()
    }

    private func tick() {
        logItemTiming()
        syncTransportWithPause()
        refreshSubtitle()
        refreshSoftwareTransport()
        verifyAutoSidecar()   // an auto-applied sidecar that never produced a cue must not stay selected
        // The subtitle auto-pick re-runs every tick until it sticks. Running it only when the TRACK COUNT
        // changed made the pick depend on an accident of the two files: switch from a Polish-only release to one carrying
        // English and, if both happen to enumerate the same number of tracks, nothing re-ran — the menu
        // listed English while the engine had nothing applied, and only picking it by hand fixed it. The
        // call is self-guarding (latched once it sticks, and inert unless the choice is still `.off`).
        autoPickSubtitleIfNeeded()
        refreshTrackInventory()
        if automaticSidecarNeedsReview { reconsiderAutomaticSidecar() }
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        subtitleTimer?.invalidate()
        subtitleTimer = nil
    }
    isolated deinit { systemPlaybackOwner.stop() }
    private func setUpSubtitleLabel() {
        let host = contentOverlayView ?? view!
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.numberOfLines = 0
        subtitleLabel.textAlignment = .center
        subtitleLabel.isHidden = true
        // Font/colour/edge come from the viewer's caption settings (CC-11) and are re-applied per cue, so a
        // change made while the player is open takes effect on the next line rather than the next playback.
        startObservingCaptionSettings(center: captionSettingsCenter, name: captionSettingsName)
        // Behind the text label: an external text track chosen over a bitmap one should read on top.
        subtitleImageView.contentMode = .scaleToFill
        subtitleImageView.isHidden = true
        host.addSubview(subtitleImageView)
        host.addSubview(subtitleLabel)
        NSLayoutConstraint.activate([
            subtitleLabel.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: host.safeAreaLayoutGuide.bottomAnchor, constant: -40),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: host.safeAreaLayoutGuide.leadingAnchor, constant: 48),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: host.safeAreaLayoutGuide.trailingAnchor, constant: -48),
        ])
        setUpSubtitleWindow(in: host)
    }

    /// Push the available addon (OpenSubtitles) subtitles + the language allow-list in, and
    /// rebuild the menu if anything changed.
    func setSubtitleOptions(external: [PlayerHost.ExternalSub], sourceStream: Int? = nil,
                            currentStream: Int? = nil, lookupSkipped: Bool = false,
                            allowedLanguages: Set<String>, maxPerLanguage: Int) {
        // A subtitle query is ranked against one exact file (hash + release name). SwiftUI may render once after
        // the player has switched files but before that asynchronous query is replaced. Treat those old results
        // as absent rather than auto-picking the previous file's winner for the new source and latching it.
        let belongsToCurrentStream = sourceStream == nil || currentStream == nil || sourceStream == currentStream
        let playable = belongsToCurrentStream
            ? external.filter { !unavailableExternalSubtitleURLs.contains($0.url) }
            : []
        // The lookup publishes its result (with the stream it was resolved against) even when it found
        // nothing, so a result for the current stream is the authoritative end of the inventory. A skipped
        // lookup (disabled, or no title id) never publishes one and is settled from the start.
        let settled = lookupSkipped || (sourceStream != nil && sourceStream == currentStream)
        guard playable != externalSubtitles || allowedLanguages != allowedSubtitleLanguages
            || maxPerLanguage != maxSubtitlesPerLanguage || settled != externalInventorySettled else { return }
        externalInventorySettled = settled
        if let request = subtitleResyncRequest, !playable.contains(request.subtitle) {
            cancelSubtitleResync()
        }
        externalSubtitles = playable
        allowedSubtitleLanguages = allowedLanguages
        maxSubtitlesPerLanguage = maxPerLanguage
        refreshTrackMenu()
        // The addon lookup is a network round-trip, so its results usually arrive after the file's own
        // tracks were enumerated and found wanting. Re-attempt now that there is something to pick.
        autoPickSubtitleIfNeeded()
    }

    /// Push the selectable streams (already dead-filtered) + which is current. Updates the
    /// Stream menu and the Info-panel file name.
    func setStreams(_ streams: [PlayerHost.Stream], current: Int) {
        let label = streams.first { $0.id == current }?.label
        guard streams != self.streams || current != currentStreamID || label != currentStreamLabel else { return }
        // A stream switch → the new file has its own tracks; re-run the language auto-pick. The SELECTION
        // has to go with the latch: it names a track id from the previous container (or a sidecar the
        // reload dropped), and the auto-pick refuses to run unless the choice reads `.off`. Clearing only
        // the latch left the menu ticking a track from a file that stopped playing, with nothing on
        // screen — the very symptom the single-owner change was made to end, surviving every fallback.
        if current != currentStreamID {
            DenLog.shared.subtitle(.info, .sessionReplaced)
            resetSubtitleDiagnostics()
            didAutoPickAudio = false
            resetForeignAudioWatch()
            didAutoPickSubtitle = false
            autoPickedSidecar = false
            automaticSidecarNeedsReview = false
            externalInventorySettled = false
            subtitleChoice = .off
            subtitleSelectionChangedAfterLoad = false
            autoSidecarAppliedAt = nil
            sidecarFallbacks = []
            sparseSidecarFallbacks = []
            (sidecarEverProducedCues, sidecarReloadAttempted, currentSidecarURL) = (false, false, nil)
            unavailableExternalSubtitleURLs = []
            selectedAudioID = nil
            // The counts describe the PREVIOUS container, and the menu is built from track ids that only
            // mean anything inside it. Two files with the same number of tracks would otherwise leave the
            // old file's rows on screen.
            lastAudioCount = -1
            lastSubtitleCount = -1
            trackWatchStartedAt = nil
            didRedemuxForEmptyTracks = false
        }
        self.streams = streams
        currentStreamID = current
        currentStreamLabel = label
        refreshTrackMenu()
        refreshMetadata()
    }

    /// Show or hide the one-click smaller-release item in the transport bar without rebuilding on fresh closures.
    func setSmallerStreamAction(title: String?, action: (() -> Void)?) {
        let hadAction = onSwitchToSmallerStream != nil
        onSwitchToSmallerStream = action
        let effectiveTitle = action == nil ? nil : title
        guard effectiveTitle != smallerStreamTitle || (action != nil) != hadAction else { return }
        smallerStreamTitle = effectiveTitle
        refreshTrackMenu()
    }

    private func mountAetherView() {
        guard !aetherViewMounted else { return }
        let host = contentOverlayView ?? view!
        host.insertSubview(aetherView, at: 0)
        aetherView.frame = host.bounds
        aetherView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        engine.bind(view: aetherView)
        aetherViewMounted = true
    }

    private func unmountAetherView() {
        guard aetherViewMounted else { return }
        engine.unbind(view: aetherView)
        aetherView.removeFromSuperview()
        aetherViewMounted = false
    }
    // Plain ±10s fallback for skip-item callbacks. Native left/right and hold behavior otherwise belongs to
    // AVKit; the software path handles its own arrows above because it has no AVPlayer.
    // path — the software path has no AVPlayer at all (the engine nils `currentAVPlayer` when it
    // switches to its own render pipeline), so seeking through the transport's player would be a
    // no-op there.
    nonisolated func skipToNextItem(for playerViewController: AVPlayerViewController) {
        Task { @MainActor in
            let target = engine.duration > 0
                ? min(engine.duration, engine.currentTime + 10)
                : engine.currentTime + 10
            onSeek?(target)
            await engine.seek(to: target)
        }
    }
    nonisolated func skipToPreviousItem(for playerViewController: AVPlayerViewController) {
        Task { @MainActor in
            let target = max(0, engine.currentTime - 10)
            onSeek?(target)
            await engine.seek(to: target)
        }
    }
}
