import AetherEngine
import CoreGraphics
import DenKit
import Foundation
import Testing
@testable import Den

/// Bitmap subtitles (PGS / DVB / DVD / XSUB) are a picture of text, positioned by the author. Placing
/// them is the whole job — the engine hands over a finished image and a rect normalised against the
/// source frame, and Den dropped both until now.
@MainActor
@Suite("Bitmap subtitle placement")
struct BitmapSubtitleTests {
    private let video = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test("a normalised cue maps onto the picture rect")
    func test_mapsOntoVideoRect() {
        // A caption band across the lower fifth, as PGS typically authors dialogue.
        let position = CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.15)
        let frame = PlayerHostController.imageCueFrame(position, in: video)
        #expect(frame == CGRect(x: 192, y: 864, width: 1536, height: 162))
    }

    /// The picture is not always at the origin — a letterboxed player offsets it, and a cue placed against
    /// the view instead of the picture lands in the black bar.
    @Test("an offset picture offsets the cue with it")
    func test_offsetVideoRect() {
        let letterboxed = CGRect(x: 0, y: 140, width: 1920, height: 800)
        let frame = PlayerHostController.imageCueFrame(CGRect(x: 0, y: 0.5, width: 1, height: 0.5),
                                                       in: letterboxed)
        #expect(frame.minY == 540, "half way down the PICTURE, not the screen")
        #expect(frame.height == 400)
        #expect(frame.width == 1920)
    }

    @Test("the corners of the frame are reachable")
    func test_edges() {
        let full = PlayerHostController.imageCueFrame(CGRect(x: 0, y: 0, width: 1, height: 1), in: video)
        #expect(full == video, "a full-frame cue covers exactly the picture")

        let corner = PlayerHostController.imageCueFrame(CGRect(x: 1, y: 1, width: 0, height: 0), in: video)
        #expect(corner.origin == CGPoint(x: 1920, y: 1080))
        #expect(corner.size == .zero, "a zero-sized cue stays zero-sized rather than filling the screen")
    }

    /// A player that hasn't laid out yet reports nothing; the maths must stay finite rather than produce
    /// NaN frames that UIKit then rejects.
    @Test("an empty picture rect yields an empty frame, not a NaN one")
    func test_zeroVideoRect() {
        let frame = PlayerHostController.imageCueFrame(CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
                                                       in: .zero)
        #expect(frame == .zero)
        #expect(!frame.origin.x.isNaN && !frame.height.isNaN)
    }
}

/// A 2-hour PGS track is ~1500–2000 cues, each holding a decoded RGBA image, and keeping them all is what
/// jetsammed the Apple TV upstream (AetherEngine#31). The engine keeps a ~90s window for exactly that
/// reason and re-sends it every tick. Den must hold that window and nothing older: a list that appended
/// instead of replaced would rebuild the leak one tick at a time.
@MainActor
@Suite("Bitmap cue retention")
struct BitmapCueRetentionTests {
    /// A 1×1 image stands in for a decoded cue; the size is irrelevant to what is kept.
    private static func bitmap() throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return try #require(context.makeImage())
    }

    /// The engine's window at `now`: cues every 3 s from 90 s back to `now`.
    private static func window(at now: Double, image: CGImage) -> [SubtitleCue] {
        stride(from: max(0, now - 90), through: now, by: 3).map { start in
            SubtitleCue(id: Int(start * 10), startTime: start, endTime: start + 2.5,
                        body: .image(SubtitleImage(cgImage: image, position: CGRect(x: 0.1, y: 0.8,
                                                                                    width: 0.8, height: 0.1))))
        }
    }

    @Test("two hours of image cues leave Den holding only the engine's current window")
    func test_holdsOnlyTheCurrentWindow() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let image = try Self.bitmap()
        var last: [SubtitleCue] = []
        // Two complete, disjoint windows at the start and end of the same two-hour track prove replacement:
        // an append regression leaves both windows resident. Replaying all 1,440 delivery ticks only queues
        // thousands of production diagnostics in the shared logger without strengthening that assertion.
        for now in [90.0, 7200.0] {
            last = Self.window(at: now, image: image)
            host.applySubtitleCues(last)
        }
        #expect(host.imageCaptions.count == last.count, "no more cues than the engine's own window")
        #expect(host.imageCaptions.count <= 31, "a ~90 s window at one cue per 3 s")
        #expect(host.imageCaptions.allSatisfy { $0.start >= 7200 - 90 }, "nothing older than the window survives")
    }

    /// Switching to a text track, or off, must drop the images too, not leave the last window pinned.
    @Test("a window with no image cues releases the images held before it")
    func test_emptyWindowReleasesImages() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.applySubtitleCues(Self.window(at: 600, image: try Self.bitmap()))
        #expect(!host.imageCaptions.isEmpty)
        host.applySubtitleCues([SubtitleCue(id: 1, startTime: 601, endTime: 603, body: .text("Hello"))])
        #expect(host.imageCaptions.isEmpty, "the previous track's images are gone")
        #expect(host.captions.map(\.text) == ["Hello"])
    }
}

/// The subtitle traces must count a bitmap on screen as a drawn subtitle. They counted text captions only,
/// so a PGS track whose pictures were showing logged `sub: BLANK … nearest=none` every five seconds and
/// "held but not drawn" after twenty — sending the investigation after a timebase bug that wasn't there.
/// The cue times are the device log's, from The Descendants (2011) resumed at ~4625 s.
@MainActor
@Suite("Bitmap subtitle traces")
struct BitmapSubtitleTraceTests {
    private static let recorded: [(start: Double, end: Double)] = [
        (4625.663, 4629.959), (4630.126, 4634.130), (4634.296, 4638.300), (4638.467, 4641.929),
        (4643.514, 4645.224), (4645.391, 4649.186), (4649.937, 4651.689),
    ]

    private static func host() throws -> PlayerHostController {
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.view.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        host.view.layoutIfNeeded()
        host.applySubtitleCues(recorded.enumerated().map { index, cue in
            SubtitleCue(id: index, startTime: cue.start, endTime: cue.end,
                        body: .image(SubtitleImage(cgImage: image, position: CGRect(x: 0.3, y: 0.89,
                                                                                    width: 0.38, height: 0.055))))
        })
        return host
    }

    @Test("a bitmap cue covering the clock is reported as drawing")
    func test_bitmapOnScreenIsDrawing() throws {
        let host = try Self.host()
        host.refreshSubtitle(at: 4644.0)
        #expect(!host.subtitleImageView.isHidden, "the cue covering the clock is on screen")
        guard let heartbeat = host.subtitleTrace.lastHeartbeat,
              case .heartbeat(let drawing, _, _, _, _, _, _, _, _, _) = heartbeat else {
            Issue.record("missing heartbeat")
            return
        }
        #expect(drawing)
    }

    @Test("bitmap cues drawn over twenty seconds raise no 'held but not drawn'")
    func test_noFalseMiss() throws {
        let host = try Self.host()
        host.refreshSubtitle(at: 4644.0)
        #expect(!host.subtitleTrace.loggedMiss, "a bitmap was on screen, so nothing was missed")
    }

    @Test("the nearest cue in the heartbeat includes bitmaps, not none")
    func test_nearestIncludesBitmaps() throws {
        let host = try Self.host()
        host.refreshSubtitle(at: 4644.0)
        guard let heartbeat = host.subtitleTrace.lastHeartbeat,
              case .heartbeat(_, _, _, _, _, _, _, _, let nearest, _) = heartbeat else {
            Issue.record("missing heartbeat")
            return
        }
        #expect(nearest?.start == 4643.514 && nearest?.end == 4645.224)
    }

    @Test("a gap between lines logs no BLANK heartbeat and no 'held but not drawn'")
    func test_gapIsSilent() throws {
        let host = try Self.host()
        host.refreshSubtitle(at: 4642.8)   // the gap between 4641.9 and 4643.5, as logged
        #expect(host.subtitleImageView.isHidden)
        #expect(host.subtitleTrace.lastHeartbeat == nil)
        #expect(!host.subtitleTrace.loggedMiss, "no cue covers the clock, so nothing was missed")
    }
}

/// Issue #400: The Morning Show logged "held but not drawn for 20s" with the clock at 2873.7, between a
/// cue ending 2853.6 and the next starting 2875.3. That is a 22 s dialogue gap, not a missed cue.
@MainActor
@Suite("Held-but-not-drawn warning")
struct HeldButNotDrawnTests {
    private static func host(_ cues: [SubtitleCue]) throws -> PlayerHostController {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        host.view.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        host.applySubtitleCues(cues)
        return host
    }

    @Test("a long dialogue gap raises no warning")
    func test_gapRaisesNothing() throws {
        let host = try Self.host([
            SubtitleCue(id: 1, startTime: 2852.3, endTime: 2853.6, body: .text("I see.")),
            SubtitleCue(id: 2, startTime: 2875.3, endTime: 2877.0, body: .text("Take me home, please.")),
        ])
        host.refreshSubtitle(at: 2873.7)
        #expect(!host.subtitleTrace.loggedMiss)
        #expect(host.subtitleTrace.lastHeartbeat == nil)
    }

    @Test("a production text cue starts a miss only when its UIKit presentation disappears")
    func test_continuousPresentationMissWarnsAfterThreshold() throws {
        let host = try Self.host([
            SubtitleCue(id: 1, startTime: 2870.0, endTime: 2877.0, body: .text("Take me home, please.")),
        ])
        host.refreshSubtitle(at: 2873.7)
        #expect(!host.subtitleLabel.isHidden)
        host.subtitleLabel.isHidden = true
        host.subtitleTrace.lastHeartbeatAt = .distantPast
        host.refreshSubtitle(at: 2873.7)
        #expect(!host.subtitleTrace.loggedMiss, "the interval starts at the first observed presentation failure")
        #expect(host.subtitleTrace.lastHeartbeat != nil, "a real miss logs its heartbeat")
        host.subtitleTrace.missStartedAt = Date().addingTimeInterval(-21)
        host.refreshSubtitle(at: 2873.7)
        #expect(host.subtitleTrace.loggedMiss)
        guard let heartbeat = host.subtitleTrace.lastHeartbeat,
              case .heartbeat(let drawing, let partial, _, _, _, _, _, _, _, _) = heartbeat else {
            Issue.record("a real miss keeps its heartbeat")
            return
        }
        #expect(!drawing && !partial, "nothing is presented: BLANK, not PARTIAL")
    }

    @Test("gap, recovery, seek and track replacement reset the continuous miss")
    func test_missResetBoundaries() throws {
        let host = try Self.host([
            SubtitleCue(id: 1, startTime: 10, endTime: 40, body: .text("A long cue")),
        ])
        host.refreshSubtitle(at: 10)
        host.subtitleLabel.isHidden = true
        host.refreshSubtitle(at: 10)
        host.subtitleTrace.missStartedAt = Date().addingTimeInterval(-21)

        host.refreshSubtitle(at: 20) // source-time jump: a seek, even though the same cue still covers it
        #expect(!host.subtitleTrace.loggedMiss)
        host.subtitleTrace.missStartedAt = Date().addingTimeInterval(-21)
        host.subtitleChoice = .embedded(2)
        host.refreshSubtitle(at: 20)
        #expect(!host.subtitleTrace.loggedMiss, "track replacement starts its own interval")

        host.subtitleLabel.isHidden = false
        host.refreshSubtitle(at: 20)
        #expect(host.subtitleTrace.missStartedAt == nil, "successful presentation clears the miss")
        host.refreshSubtitle(at: 50)
        #expect(host.subtitleTrace.missStartedAt == nil, "a dialogue gap remains clear")
    }

    @Test("sanitized-empty input is a gap, while rich text is presented")
    func test_sanitizedAndRichTextBoundaries() throws {
        let empty = try Self.host([
            SubtitleCue(id: 1, startTime: 10, endTime: 20, body: .text(#"{\p1}m 0 0 l 10 10{\p0}"#)),
        ])
        empty.refreshSubtitle(at: 15)
        #expect(empty.captions.isEmpty)
        #expect(empty.subtitleTrace.missStartedAt == nil)

        let rich = try Self.host([
            SubtitleCue(id: 2, startTime: 10, endTime: 20,
                        body: .richText([SubtitleTextRun(text: "Styled", color: nil, isBold: true)])),
        ])
        rich.refreshSubtitle(at: 15)
        #expect(!rich.subtitleLabel.isHidden)
        #expect(rich.subtitleTrace.missStartedAt == nil)
    }
}

/// The picture is not the player. A 2.39:1 film in a 16:9 player leaves black bars, and a cue placed
/// against the container instead of the picture sits in them — which is what `softwareDisplaySize`
/// (AetherEngine#353) exists to prevent.
@MainActor
@Suite("Picture rect from the settled display size")
struct PictureRectTests {
    private let player = CGRect(x: 0, y: 0, width: 1920, height: 1080)

    @Test("a scope film is letterboxed inside a 16:9 player")
    func test_letterbox() {
        let rect = PlayerHostController.pictureRect(displaySize: CGSize(width: 2390, height: 1000),
                                                    in: player)
        #expect(rect.width == 1920, "width fills; height is what gives")
        #expect(abs(rect.height - 803.35) < 0.5)
        #expect(abs(rect.midY - player.midY) < 0.01, "centred, so the bars are equal")
        #expect(rect.minY > 0, "the picture starts below the top of the player")
    }

    @Test("a 4:3 film is pillarboxed")
    func test_pillarbox() {
        let rect = PlayerHostController.pictureRect(displaySize: CGSize(width: 4, height: 3), in: player)
        #expect(rect.height == 1080)
        #expect(rect.width == 1440)
        #expect(rect.minX == 240)
    }

    @Test("a matching aspect fills the player exactly")
    func test_exactFit() {
        #expect(PlayerHostController.pictureRect(displaySize: CGSize(width: 16, height: 9),
                                                 in: player) == player)
    }

    /// nil until the first sample buffer, and zero-sized in degenerate cases — neither may produce a NaN
    /// rect or hide the subtitle.
    @Test("an unknown or unusable size falls back to the whole container")
    func test_fallbacks() {
        #expect(PlayerHostController.pictureRect(displaySize: nil, in: player) == player)
        #expect(PlayerHostController.pictureRect(displaySize: .zero, in: player) == player)
        #expect(PlayerHostController.pictureRect(displaySize: CGSize(width: 16, height: 0),
                                                 in: player) == player)
        #expect(PlayerHostController.pictureRect(displaySize: CGSize(width: 16, height: 9),
                                                 in: .zero) == .zero)
    }

    /// The two halves compose: a cue at the bottom of a letterboxed picture must land on the picture, not
    /// in the bar below it.
    @Test("a bottom-of-frame cue lands on the picture, not the black bar")
    func test_composedWithCuePlacement() {
        let picture = PlayerHostController.pictureRect(displaySize: CGSize(width: 2390, height: 1000),
                                                       in: player)
        let cue = PlayerHostController.imageCueFrame(CGRect(x: 0.1, y: 0.85, width: 0.8, height: 0.1),
                                                     in: picture)
        #expect(cue.maxY <= picture.maxY + 0.01, "inside the picture")
        #expect(cue.maxY < player.maxY, "and clear of the bottom bar")
    }

    /// What the fallback costs when it is taken on a route that HAS a size to offer. `softwareDisplaySize`
    /// is nil on the native route, so a hardware-decoded scope film fell back to the container and drew
    /// every cue a third taller than the disc authored — reported from the sofa as subtitles that "look
    /// larger than normally". The size has to come from whichever route is decoding.
    @Test("falling back to the container oversizes a cue on a scope film")
    func test_containerFallbackOversizesCue() {
        let scope = CGSize(width: 2390, height: 1000)
        let normalised = CGRect(x: 0.1, y: 0.85, width: 0.8, height: 0.1)
        let onPicture = PlayerHostController.imageCueFrame(
            normalised, in: PlayerHostController.pictureRect(displaySize: scope, in: player))
        let onContainer = PlayerHostController.imageCueFrame(
            normalised, in: PlayerHostController.pictureRect(displaySize: nil, in: player))
        #expect(onContainer.height > onPicture.height * 1.3, "visibly larger, not a rounding difference")
        #expect(onContainer.maxY > onPicture.maxY + 100, "and pushed well below where the disc put it")
    }
}
