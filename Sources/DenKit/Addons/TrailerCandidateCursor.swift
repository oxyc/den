import AVFoundation
import CoreMedia
import Foundation

/// The one candidate-selection path for native trailer players (tvOS `TrailerPlayerModel`, iOS
/// `MobileTrailerCandidatePlayer`), so a trailer that plays in one place plays in the other.
///
/// Candidates arrive best-first from the resolver. The cursor skips ones refused earlier this session, and
/// advances on two outcomes: an AVFoundation item failure refuses that URL session-wide; a portrait video only
/// advances, since the URL itself plays. Each player keeps its own platform lifecycle around it.
public struct TrailerCandidateCursor: Sendable {
    /// What a candidate's video track says about how it may be presented.
    public enum Shape: Sendable, Equatable {
        /// Landscape. `preCropped` when the clean aperture already trims the letterbox (den-reel's baked `clap`).
        case landscape(preCropped: Bool)
        /// Taller than wide: a sliver in a landscape hero, so the cursor moves past it.
        case portrait
    }

    private var candidates: [URL]
    private var index = 0
    private let refused: RefusedTrailers

    public init(candidates: [URL], refused: RefusedTrailers = .shared) {
        self.refused = refused
        self.candidates = refused.playable(candidates)
    }

    /// The candidate to load now; nil once every candidate has been passed over.
    public var current: URL? {
        candidates.indices.contains(index) ? candidates[index] : nil
    }

    /// The current candidate's item failed: remember it for the session and move on.
    @discardableResult
    public mutating func refuseCurrent() -> URL? {
        if let current { refused.record(current) }
        return skipCurrent()
    }

    /// The current candidate plays but has the wrong shape: move on without refusing it.
    @discardableResult
    public mutating func skipCurrent() -> URL? {
        index += 1
        return current
    }

    /// Read the video track's presentation dimensions. Nil when the track or its format can't be read, in which
    /// case the candidate keeps playing (a failed item is reported through its status instead).
    public static func shape(of asset: AVAsset) async -> Shape? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let format = try? await track.load(.formatDescriptions).first else { return nil }
        let full = CMVideoFormatDescriptionGetPresentationDimensions(
            format, usePixelAspectRatio: true, useCleanAperture: false)
        let clean = CMVideoFormatDescriptionGetPresentationDimensions(
            format, usePixelAspectRatio: true, useCleanAperture: true)
        return shape(full: full, clean: clean)
    }

    static func shape(full: CGSize, clean: CGSize) -> Shape? {
        guard full.width > 0, full.height > 0 else { return nil }
        if full.height > full.width { return .portrait }
        return .landscape(preCropped: clean.height < full.height * 0.98)
    }
}
