import AetherEngine
import AVKit
import DenKit
import UIKit

/// Subtitle rendering — split from `PlayerHostController` so that file stays about hosting the player.
///
/// Den draws two kinds of cue from one stream. Text is a label pinned near the bottom, styled from the
/// viewer's caption settings. Bitmap cues (PGS / DVB / DVD / XSUB, which the engine decodes for us) are a
/// picture of text, so they go where the author put them — a PGS track positions signs and dialogue very
/// differently, and pinning them to the bottom would stack a sign over the dialogue it belongs beside.
extension PlayerHostController {
    /// A track/session replacement owns a fresh diagnostic generation even when the next track reuses the same
    /// cue ids and timings. No prior content or de-duplication state can suppress the replacement's metadata.
    func resetSubtitleDiagnostics() {
        subtitleTrace = SubtitleTrace(generation: subtitleTrace.generation &+ 1)
    }

    /// Strip ASS override blocks (`{\an8}`), HTML tags (`<i>`), and convert ASS line breaks so
    /// a plain text label reads cleanly. (Full styled ASS would need a libass renderer.)
    static func plainText(_ raw: String) -> String {
        // Vector drawings FIRST: between `{\p1}` and `{\p0}` an ASS line carries drawing coordinates, not
        // words. Stripping the braces alone leaves "m 0 0 l 100 0 100 100 0 100" on screen as though it
        // were dialogue — so the whole run goes, not just its markers.
        raw.replacingOccurrences(of: #"\{\\p[1-9][0-9]*\}[\s\S]*?(\{\\p0\}|$)"#, with: "",
                                 options: .regularExpression)
            .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\[Nn]"#, with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Caption: Equatable {
        let text: String
        let runs: [SubtitleTextRun]?
        let start: Double
        let end: Double
        let logKind: SubtitleDiagnosticEvent.CueKind
        /// The engine cue this was sanitised from, so the same cue re-sent in the next window is reused
        /// rather than run through the sanitiser's regexes again.
        let source: Source?

        struct Source: Equatable {
            let cueID: Int
            let raw: String
            let runs: [SubtitleTextRun]?
            /// A replacement track may reuse the exact id, timing and dialogue. Keeping the diagnostic
            /// generation in the reuse key preserves sanitiser caching within one track without suppressing the
            /// replacement track's new arrival metadata.
            let generation: UInt64
        }

        init(text: String, runs: [SubtitleTextRun]? = nil, start: Double, end: Double,
             source: Source? = nil, logKind: SubtitleDiagnosticEvent.CueKind = .text) {
            self.text = text
            self.runs = runs
            self.start = start
            self.end = end
            self.source = source
            self.logKind = logKind
        }
    }

    /// Split the engine's cue stream into the two things Den draws.
    ///
    /// Held only for as long as the engine holds them: it keeps a ~90s window precisely because a 2-hour
    /// PGS track is ~1500-2000 cues each retaining a decoded RGBA image, which caused jetsam on Apple TV 4K
    /// upstream (AetherEngine#31). Mirroring its list cannot outgrow it.
    func applySubtitleCues(_ cues: [SubtitleCue]) {
        var text: [Caption] = []
        var fresh: [Caption] = []
        var images: [ImageCaption] = []
        // The engine re-sends its whole window each time a cue lands, so nearly every cue in it was
        // sanitised and logged on an earlier delivery.
        let previous = Dictionary(captions.compactMap { caption in caption.source.map { ($0.cueID, caption) } },
                                  uniquingKeysWith: { first, _ in first })
        for cue in cues {
            switch cue.body {
            case .image(let bitmap):
                images.append(ImageCaption(image: bitmap.cgImage, position: bitmap.position,
                                           start: cue.startTime, end: cue.endTime))
            case .text(let raw):
                appendTextCue(.init(cueID: cue.id, raw: raw, runs: nil,
                                    generation: subtitleTrace.generation), cue: cue, previous: previous,
                              to: &text, fresh: &fresh)
                continue
            case .richText(let runs):
                appendTextCue(.init(cueID: cue.id, raw: runs.map(\.text).joined(), runs: runs,
                                    generation: subtitleTrace.generation), cue: cue,
                              previous: previous, to: &text, fresh: &fresh)
                continue
            @unknown default:
                guard let raw = cue.text else { continue }
                let cleaned = Self.plainText(raw)
                // A line that had content and came out empty is a line the viewer never sees. The
                // sanitiser strips ASS override blocks and HTML tags, so a cue that is ONLY markup —
                // a positioned sign, a drawing command — reduces to nothing and vanishes without trace.
                // Reported as "it flows well, then suddenly drops a sentence", which had no log line at
                // all behind it. This is the only place a text cue can disappear silently.
                // Record any change the sanitiser makes, not only a total wipe, but never the arbitrary
                // before/after dialogue: the result class and timing identify the rendering path safely.
                if cleaned != raw.trimmingCharacters(in: .whitespacesAndNewlines) {
                    DenLog.shared.subtitle(.debug, .sanitised(
                        start: cue.startTime, result: cleaned.isEmpty ? .empty : .changed))
                }
                // An empty result is not a caption. Appending it joined a blank line into the visible
                // text, which shifts the whole caption up a row and reports a miss the viewer can see
                // nothing wrong with. The drop is already logged above.
                guard !cleaned.isEmpty else { continue }
                let caption = Caption(text: cleaned, start: cue.startTime, end: cue.endTime, logKind: .unknown)
                text.append(caption)
                fresh.append(caption)
            }
        }
        // Which of the two paths a track actually took. Text and bitmap cues both end up as words on the
        // screen, so "subtitles appeared" does not say which one drew them — and a bitmap track that
        // silently fell back to a text sidecar looks like success from the sofa.
        if (captions.isEmpty && !text.isEmpty) || (imageCaptions.isEmpty && !images.isEmpty) {
            DenLog.shared.subtitle(.info, .cueInventory(textCount: text.count, imageCount: images.count))
            subtitleTrace.loggedPlacement = false   // a newly selected track gets its own placement trace
            resetSubtitlePresentationTrace()
            // A newly selected track is a different set of cues; forget what the last one had logged so
            // this one is recorded in full rather than half-suppressed by matching timestamps.
            subtitleTrace.seen.removeAll()
            subtitleTrace.sequence = 0
        }
        logEveryNewCue(text: fresh, images: images)
        captions = text
        imageCaptions = images
    }

    private func appendTextCue(_ source: Caption.Source, cue: SubtitleCue, previous: [Int: Caption],
                               to text: inout [Caption], fresh: inout [Caption]) {
        // The same cue as last time: keep what the sanitiser made of it, with this delivery's timing.
        if let known = previous[source.cueID], known.source == source {
            text.append(Caption(text: known.text, runs: known.runs, start: cue.startTime, end: cue.endTime,
                                source: source, logKind: known.logKind))
            return
        }
        let raw = source.raw
        let cleaned = Self.plainText(raw)
        if cleaned != raw.trimmingCharacters(in: .whitespacesAndNewlines) {
            DenLog.shared.subtitle(.debug, .sanitised(
                start: cue.startTime, result: cleaned.isEmpty ? .empty : .changed))
        }
        guard !cleaned.isEmpty else { return }
        // Changed text no longer has the same run offsets, so render that unusual cue safely as plain.
        let styled = cleaned == raw.trimmingCharacters(in: .whitespacesAndNewlines) ? source.runs : nil
        let caption = Caption(text: cleaned, runs: styled, start: cue.startTime, end: cue.endTime, source: source)
        text.append(caption)
        fresh.append(caption)
    }

    /// Metadata for every cue the engine hands over, logged exactly once, in arrival order.
    ///
    /// The heartbeat reports only the cue NEAREST the clock, so a line that never happens to be nearest
    /// leaves no trace — which is why "was this line ever delivered?" kept being unanswerable. Recording
    /// each cue's kind and timing on arrival shows whether the engine delivered a covering cue without
    /// retaining or transmitting the dialogue it contained.
    ///
    /// Once each, keyed by the engine's bounded cue id and timing (or timing for an unknown cue kind), because
    /// the window is re-sent every few seconds and repeating a hundred unchanged cues per tick would bury the
    /// arrivals. `seq` numbers them so non-monotonic
    /// arrival — a real failure mode for this engine (upstream #145) — is visible as an out-of-order run.
    private func logEveryNewCue(text: [Caption], images: [ImageCaption]) {
        for cue in text {
            let key = cue.source.map { String(format: "t-id%d-%.3f-%.3f", $0.cueID, cue.start, cue.end) }
                ?? String(format: "t%.3f-%.3f", cue.start, cue.end)
            guard subtitleTrace.seen.insert(key).inserted else { continue }
            subtitleTrace.sequence += 1
            DenLog.shared.subtitle(.info, .arrived(
                sequence: subtitleTrace.sequence,
                cue: .init(start: cue.start, end: cue.end, kind: cue.logKind)))
        }
        for cue in images {
            let key = String(format: "i%.3f-%.3f", cue.start, cue.end)
            guard subtitleTrace.seen.insert(key).inserted else { continue }
            subtitleTrace.sequence += 1
            DenLog.shared.subtitle(.info, .arrived(
                sequence: subtitleTrace.sequence,
                cue: .init(start: cue.start, end: cue.end,
                           kind: .bitmap(width: cue.image.width, height: cue.image.height))))
        }
    }

    /// The caption window the viewer may have set in the system caption style: a box around the whole text
    /// block, padded out from it and drawn under it. Hidden unless they set one (`refreshSubtitle`).
    func setUpSubtitleWindow(in host: UIView) {
        subtitleWindow.translatesAutoresizingMaskIntoConstraints = false
        subtitleWindow.isHidden = true
        applyCaptionWindowStyle()
        host.insertSubview(subtitleWindow, belowSubview: subtitleLabel)
        NSLayoutConstraint.activate([
            subtitleWindow.leadingAnchor.constraint(equalTo: subtitleLabel.leadingAnchor, constant: -16),
            subtitleWindow.trailingAnchor.constraint(equalTo: subtitleLabel.trailingAnchor, constant: 16),
            subtitleWindow.topAnchor.constraint(equalTo: subtitleLabel.topAnchor, constant: -8),
            subtitleWindow.bottomAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 8),
        ])
    }

    func applyCaptionWindowStyle() {
        subtitleWindow.backgroundColor = captionStyle.window
        subtitleWindow.layer.cornerRadius = captionStyle.windowCornerRadius
    }

    func refreshSubtitle() {
        // Cue times are in source PTS — sync to the displayed frame's source time, not wall-clock
        // playback time (they diverge after seeks / on variable-rate sources). The manual delay
        // nudges that lookup to absorb any residual offset.
        refreshSubtitle(at: engine.clock.sourceTime - subtitleDelay)
    }

    /// Draw whatever covers `now` (source time, delay applied) and feed the traces what was drawn.
    func refreshSubtitle(at now: Double) {
        let active = captions.filter { $0.start <= now && now <= $0.end }
        // The tick runs 30 times a second and a line stays up for seconds, so the label is styled and set
        // only when what covers the clock changes — not re-rendered, identically, on every tick.
        if active != drawnCaptions { drawCaptions(active) }
        let image = refreshSubtitleImage(at: now)
        let presentation = subtitlePresentation(activeText: active, activeImage: image)
        logSubtitleHeartbeat(now: now, presentation: presentation, showingImage: image)
        reportSubtitlePresentation(now: now, presentation: presentation)
    }

    private func drawCaptions(_ active: [Caption]) {
        captionRenders += 1
        drawnCaptions = active
        let text = active.map(\.text).joined(separator: "\n")
        drawnCaptionText = text
        let attributed = NSMutableAttributedString(string: "")
        for (index, caption) in active.enumerated() {
            if index > 0 { attributed.append(CaptionAppearance.attributedText("\n", style: captionStyle)) }
            attributed.append(caption.runs.map { CaptionAppearance.attributedText($0, style: captionStyle) }
                ?? CaptionAppearance.attributedText(caption.text, style: captionStyle))
        }
        subtitleLabel.attributedText = attributed
        subtitleLabel.isHidden = text.isEmpty
        subtitleWindow.isHidden = text.isEmpty || captionStyle.window == nil
    }

    /// State for the subtitle traces. One value rather than loose flags on the controller: they are reset
    /// together whenever a track changes, and a reset that misses one produces a trace that silently never
    /// fires again.
    struct SubtitleTrace {
        /// Monotonic identity for the selected track/session. This also fences the retained text-sanitiser cache.
        var generation: UInt64 = 0
        /// The placement numbers are identical for every cue in a track; one line per track, not per cue.
        var loggedPlacement = false
        /// The current continuous expected-but-not-presented interval. A dialogue gap, successful draw, cue
        /// replacement, seek or track replacement clears all three values together.
        var missStartedAt: Date?
        var missKey: String?
        var lastSourceTime: Double?
        var loggedMiss = false
        /// Last periodic snapshot, so the heartbeat costs one line every few seconds rather than 30 a second.
        var lastHeartbeatAt = Date.distantPast
        /// What the last snapshot said. Repeating an unchanged typed event adds nothing and buries the change.
        var lastHeartbeat: SubtitleDiagnosticEvent?
        /// Cues already written to the log, keyed by bounded cue id or timing. The engine re-sends its whole
        /// window every few seconds; without this the arrivals are buried under a hundred repeats a tick.
        var seen: Set<String> = []
        /// Arrival order, so a non-monotonic run is visible as one (upstream #145 — cues landing on a
        /// hybrid timestamp axis arrive out of order and a stale cue outlives its clear).
        var sequence = 0
    }

    /// A periodic account of what the subtitle layer is doing, whether or not anything is wrong.
    ///
    /// Written after several rounds of asking for one more field: each earlier trace answered its own
    /// question and left the next one open, so a report of "missing now" still could not be settled
    /// without another install. This carries every input the drawing decision uses — what is selected,
    /// where the clock is, what the window holds, and the nearest cue's kind/timing — so a single timestamp
    /// from the viewer is enough to say what happened.
    private func logSubtitleHeartbeat(now: Double, presentation: SubtitlePresentation,
                                      showingImage: ImageCaption?) {
        guard Date().timeIntervalSince(subtitleTrace.lastHeartbeatAt) > 5 else { return }
        // A blank clock in a gap between loaded cues is dialogue silence; a line every five seconds for it
        // is noise. Blank with nothing loaded, or with a cue covering the clock, is still worth the line.
        let hasCues = !captions.isEmpty || !imageCaptions.isEmpty
        if !presentation.hasExpectedCue, hasCues { return }
        let starts = captions.map(\.start) + imageCaptions.map(\.start)
        let ends = captions.map(\.end) + imageCaptions.map(\.end)
        // The cue nearest the clock. Whether the window CONTAINS a cue is the
        // whole question: present but unmatched is our lookup, absent is the track.
        let nearest = (captions.map {
            SubtitleDiagnosticEvent.Cue(start: $0.start, end: $0.end, kind: $0.logKind)
        } + imageCaptions.map {
            SubtitleDiagnosticEvent.Cue(start: $0.start, end: $0.end,
                                        kind: .bitmap(width: $0.image.width, height: $0.image.height))
        })
            .min { abs($0.start - now) < abs($1.start - now) }
        var showing: [SubtitleDiagnosticEvent.CueKind] = []
        if presentation.textPresented { showing.append(.text) }
        if presentation.imagePresented, let showingImage {
            showing.append(.bitmap(width: showingImage.image.width, height: showingImage.image.height))
        }
        let drawing = presentation.hasExpectedCue && !presentation.hasMissingCue
        let event = SubtitleDiagnosticEvent.heartbeat(
            drawing: drawing, partial: presentation.hasMissingCue && presentation.hasPresentedCue,
            clock: now, delay: subtitleDelay, textCount: captions.count,
            imageCount: imageCaptions.count, windowStart: starts.min() ?? 0, windowEnd: ends.max() ?? 0,
            nearest: nearest, showing: showing)
        // Unchanged text every five seconds is noise; a change is the event worth seeing. The snapshot is
        // stamped either way, so an unchanged one (a paused clock) is next built five seconds on rather than
        // on every tick in between.
        subtitleTrace.lastHeartbeatAt = Date()
        guard event != subtitleTrace.lastHeartbeat else { return }
        subtitleTrace.lastHeartbeat = event
        DenLog.shared.subtitle(.info, event)
    }

    struct SubtitlePresentation {
        let textExpected: Bool
        let textPresented: Bool
        let imageExpected: Bool
        let imagePresented: Bool
        let missKey: String?

        var hasExpectedCue: Bool { textExpected || imageExpected }
        var hasPresentedCue: Bool { textPresented || imagePresented }
        var hasMissingCue: Bool {
            (textExpected && !textPresented) || (imageExpected && !imagePresented)
        }
    }

    /// Observe the UIKit boundary, not merely the same cue arrays used to decide what should draw. This can tell
    /// "the cue lookup found nothing" from "the lookup found a cue but its label/image is not actually presented".
    private func subtitlePresentation(activeText: [Caption], activeImage: ImageCaption?) -> SubtitlePresentation {
        let textPresented = !activeText.isEmpty && !subtitleLabel.isHidden
            && (subtitleLabel.attributedText?.length ?? 0) > 0
        let imagePresented = activeImage.map { cue in
            !subtitleImageView.isHidden && subtitleImageView.image?.cgImage === cue.image
                && !subtitleImageView.frame.isEmpty
        } ?? false
        let textExpected = !activeText.isEmpty
        let imageExpected = activeImage != nil
        let missing = (textExpected && !textPresented) || (imageExpected && !imagePresented)
        // The success and ordinary-gap paths run at 30 Hz: build no diagnostic identity there. A key is needed
        // only while timing an actual presentation miss, so cue replacement can start a fresh interval.
        let missKey: String?
        if missing {
            let textKey = activeText.map {
                "\($0.source?.cueID ?? -1):\($0.start):\($0.end)"
            }.joined(separator: ",")
            let imageKey = activeImage.map { "\($0.start):\($0.end)" } ?? ""
            missKey = "t[\(textKey)]i[\(imageKey)]"
        } else {
            missKey = nil
        }
        return SubtitlePresentation(textExpected: textExpected, textPresented: textPresented,
                                    imageExpected: imageExpected, imagePresented: imagePresented,
                                    missKey: missKey)
    }

    private func resetSubtitleMiss() {
        subtitleTrace.missStartedAt = nil
        subtitleTrace.missKey = nil
        subtitleTrace.loggedMiss = false
    }

    func resetSubtitlePresentationTrace() {
        resetSubtitleMiss()
        subtitleTrace.lastSourceTime = nil
    }

    private func reportSubtitlePresentation(now: Double, presentation: SubtitlePresentation) {
        let wallNow = Date()
        let discontinuity = subtitleTrace.lastSourceTime.map { now < $0 || abs(now - $0) > 1 } ?? false
        subtitleTrace.lastSourceTime = now
        if discontinuity { resetSubtitleMiss() }
        guard presentation.hasMissingCue else { resetSubtitleMiss(); return }
        guard let missKey = presentation.missKey else { resetSubtitleMiss(); return }
        guard subtitleTrace.missKey == missKey, let started = subtitleTrace.missStartedAt else {
            subtitleTrace.missKey = missKey
            subtitleTrace.missStartedAt = wallNow
            return
        }
        let silentFor = wallNow.timeIntervalSince(started)
        guard silentFor > 20, !subtitleTrace.loggedMiss else { return }
        subtitleTrace.loggedMiss = true
        let starts = captions.map(\.start) + imageCaptions.map(\.start)
        let ends = captions.map(\.end) + imageCaptions.map(\.end)
        // The cue on either side of the clock, and how long they last. A clock outside the whole range is a
        // timebase mismatch; a clock sitting in a gap is a track that genuinely says nothing here; and cues
        // whose end equals their start are ones no lookup could ever catch, whatever the clock reads.
        let before = zip(starts, ends).filter { $0.1 <= now }.max { $0.1 < $1.1 }
        let after = zip(starts, ends).filter { $0.0 >= now }.min { $0.0 < $1.0 }
        DenLog.shared.subtitle(.warning, .miss(
            silentFor: silentFor, clock: now, cueCount: starts.count,
            windowStart: starts.min() ?? 0, windowEnd: ends.max() ?? 0,
            previous: before.map { .init(start: $0.0, end: $0.1) },
            next: after.map { .init(start: $0.0, end: $0.1) },
            zeroLengthCount: zip(starts, ends).filter { $0.1 <= $0.0 }.count))
    }

    /// Show the bitmap cue covering `now`, laid out against the picture rather than the view.
    ///
    /// The newest wins when two overlap: PGS authors a clear event as its own cue, and a stale one left
    /// on screen is the failure mode the engine's own trim logic exists to avoid.
    /// Returns the cue it drew, or nil when none covers `now`.
    private func refreshSubtitleImage(at now: Double) -> ImageCaption? {
        // Each view write below happens only on a change: the tick runs 30 times a second, and setting a
        // view's image or visibility to what it already is still costs UIKit (and accessibility) work.
        guard let cue = imageCaptions.last(where: { $0.start <= now && now <= $0.end }) else {
            if !subtitleImageView.isHidden || subtitleImageView.image != nil {
                subtitleImageView.isHidden = true
                subtitleImageView.image = nil   // don't pin a decoded frame in memory while nothing is shown
            }
            return nil
        }
        let picture = videoRect
        let frame = Self.imageCueFrame(cue.position, in: picture)
        // Once per track, because "it looks too big" cannot be told from "the disc authored it big"
        // without the numbers: what the engine normalised the cue against, what the picture actually is,
        // and where that lands. Everything the placement depends on, in one line.
        if !subtitleTrace.loggedPlacement {
            subtitleTrace.loggedPlacement = true
            DenLog.shared.subtitle(.info, .placement(
                width: cue.image.width, height: cue.image.height,
                position: Self.rectValues(cue.position), display: displaySize.map(Self.sizeValues),
                picture: Self.rectValues(picture), frame: Self.rectValues(frame)))
        }
        if subtitleImageView.image?.cgImage !== cue.image { subtitleImageView.image = UIImage(cgImage: cue.image) }
        if subtitleImageView.frame != frame { subtitleImageView.frame = frame }
        if subtitleImageView.isHidden { subtitleImageView.isHidden = false }
        return cue
    }

    private static func rectValues(_ r: CGRect) -> [Double] {
        [Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)]
    }

    private static func sizeValues(_ s: CGSize) -> [Double] { [Double(s.width), Double(s.height)] }

    /// The on-screen frame for a cue whose position is normalised against the source frame. Multiplying by
    /// the VIDEO rect, not the view's bounds, is what keeps a subtitle on the picture rather than in the
    /// letterbox — they differ on every release whose aspect isn't the screen's.
    static func imageCueFrame(_ position: CGRect, in video: CGRect) -> CGRect {
        CGRect(x: video.minX + position.minX * video.width,
               y: video.minY + position.minY * video.height,
               width: position.width * video.width,
               height: position.height * video.height)
    }

    /// Where the picture actually is.
    ///
    /// `videoBounds` is unavailable on tvOS, so the content overlay is the container — but the overlay
    /// spans the whole player, and a 2.39:1 film inside a 16:9 player leaves black bars a cue must not be
    /// placed against. The engine publishes `softwareDisplaySize` (AetherEngine#353) — the size the
    /// renderer settled on, after the decoder resolved the aspect ratio — which is exactly what turns the
    /// container into the picture. It is nil until the first sample buffer is built, which is early enough
    /// by construction: before that there is no picture to sit over.
    private var videoRect: CGRect {
        let host = (contentOverlayView ?? view)?.bounds ?? .zero
        return Self.pictureRect(displaySize: displaySize, in: host)
    }

    /// The picture's size from whichever route is actually decoding.
    ///
    /// `softwareDisplaySize` is published by the SOFTWARE renderer and is nil on the native route, where
    /// the fallback in `pictureRect` then hands back the whole container — so a 2.39:1 film in a 16:9
    /// player had its cues scaled across the letterbox bars too, drawing them noticeably larger than the
    /// disc intended. AVKit knows the same fact as `presentationSize` when it owns the picture.
    private var displaySize: CGSize? {
        if let software = engine.softwareDisplaySize { return software }
        guard let size = engine.currentAVPlayer?.currentItem?.presentationSize,
              size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// Aspect-fit the picture inside its container, centred — which is how both hosts present it. Falls
    /// back to the whole container when the size isn't known yet, so a cue is placed roughly rather than
    /// not at all.
    static func pictureRect(displaySize: CGSize?, in container: CGRect) -> CGRect {
        guard let size = displaySize, size.width > 0, size.height > 0,
              container.width > 0, container.height > 0 else { return container }
        let scale = min(container.width / size.width, container.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: container.midX - fitted.width / 2, y: container.midY - fitted.height / 2,
                      width: fitted.width, height: fitted.height)
    }
}
