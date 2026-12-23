import Foundation

struct SelectionBody: Codable { let mode: String; let sourceOptionId: String? }
struct PrepareBody: Codable {
    let v: Int
    let contentRef, requestId: String
    let selection: SelectionBody
    let audio: [String]?
    let subtitleLanguages: [String]?
    let originalLanguage: String?
    let startAt: Double?
}
struct StartBody: Codable {
    let v: Int
    let contentRef: String?
    let preparationHandle: String?
    let selection: SelectionBody?
    let continuityId: String?
    let delivery: String
    let requestId: String
    let audio: [String]?
    let subtitleLanguages: [String]?
    let originalLanguage: String?
    let startAt: Double?
}
struct RequestBody: Codable { let v: Int; let requestId: String }
struct RenewBody: Codable { let v: Int; let requestId: String; let startAt: Double? }
struct HeartbeatBody: Codable { let v: Int }
struct HeartbeatDTO: Decodable { let alive: Bool; let v: Int }
struct ReplaceBody: Codable {
    let v: Int
    let requestId: String
    let selection: SelectionBody
    let delivery: String
    let audio: [String]?
    let subtitleLanguages: [String]?
    let originalLanguage: String?
    let startAt: Double?
}
struct TrackBody: Codable {
    let v: Int
    let requestId: String
    let audio, subtitle: String?
    let startAt: Double?
}

func normalizedHearthStartAt(_ seconds: TimeInterval?) -> Double? {
    guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
    return seconds
}
struct CapabilitiesDTO: Decodable { let minimumClientVersion, playbackSessions, v: Int }
struct UpgradeDTO: Decodable { let action, displayText: String; let v: Int }
struct ErrorDTO: Decodable { let error: String; let retryAt: Int64? }
struct ClosedDTO: Decodable {
    let closed: Bool
    let sessionId: String?
    let preparationHandle: String?
    let v: Int
}

struct RepresentationDTO: Decodable {
    struct Progress: Decodable { let percent: Int; let displayText: String? }
    struct Failure: Decodable { let code, displayText, scope: String; let retryAt: Int64? }
    struct Delivery: Decodable { let expiresAt: Int64; let kind, url: String }
    struct External: Decodable { let url: String }
    struct Notice: Decodable { let displayText: String }
    struct Track: Decodable {
        struct Delivery: Decodable { let kind: String; let format: String?; let expiresAt: Int64?; let url: String? }
        let handle, label, language: String
        let delivery: Delivery?
    }
    struct Choice: Decodable { let active: String?; let fallback: Bool; let requested: String }
    struct Selection: Decodable { let audio, subtitle: Choice }
    struct Tracks: Decodable { let audio, subtitles: [Track]; let selection: Selection }

    let allowedActions: [String]
    let availability: String
    let progress: Progress?
    let failure: Failure?
    let delivery: Delivery?
    let externalAction: External?
    let healthNotices: [Notice]?
    let preparationHandle, jobId, sessionId, continuityId, receiptId: String?
    let tracks: Tracks?
    let v: Int

    func value(relativeTo baseURL: URL) throws -> HearthPlaybackRepresentation {
        guard v == 1, let availability = HearthPlaybackAvailability(rawValue: availability) else {
            throw HearthPlaybackClientError.malformedResponse
        }
        let identities = [preparationHandle, jobId, sessionId, continuityId, receiptId].compactMap { $0 }
        guard identities.allSatisfy(validPlaybackID),
              progress.map({ (0...100).contains($0.percent) }) ?? true else {
            throw HearthPlaybackClientError.malformedResponse
        }
        let actions = Set(allowedActions.compactMap(HearthPlaybackAction.init(rawValue:)))
        let parsedFailure = failure.map {
            HearthPlaybackFailure(code: $0.code, scope: $0.scope,
                                   displayText: $0.displayText, retryAt: $0.retryAt)
        }
        let parsedDelivery: HearthPlaybackDelivery? = try delivery.map {
            guard let kind = HearthPlaybackDelivery.Kind(rawValue: $0.kind),
                  let url = resolved($0.url, relativeTo: baseURL), AddonClient.acceptsAddonURL(url) else {
                throw HearthPlaybackClientError.malformedResponse
            }
            return HearthPlaybackDelivery(kind: kind, url: url,
                                           expiresAt: Date(timeIntervalSince1970: Double($0.expiresAt) / 1_000))
        }
        let external = externalAction.flatMap { action in
            resolved(action.url, relativeTo: baseURL).flatMap { $0.scheme == "https" ? $0 : nil }
        }
        if externalAction != nil, external == nil { throw HearthPlaybackClientError.malformedResponse }
        return HearthPlaybackRepresentation(
            allowedActions: actions, availability: availability,
            progressPercent: progress?.percent, progressText: progress?.displayText,
            failure: parsedFailure, delivery: parsedDelivery, externalAction: external,
            healthNotices: healthNotices?.map(\.displayText) ?? [],
            preparationHandle: preparationHandle, jobID: jobId, sessionID: sessionId,
            continuityID: continuityId, receiptID: receiptId,
            tracks: try tracks.map { try parsedTracks($0, relativeTo: baseURL) }
        )
    }

    private func parsedTracks(_ tracks: Tracks, relativeTo baseURL: URL) throws -> HearthPlaybackTracks {
        let all = tracks.audio.map(\.handle) + tracks.subtitles.map(\.handle)
        guard Set(all).count == all.count, all.allSatisfy(validPlaybackID),
              tracks.audio.allSatisfy({ !$0.label.isEmpty && !$0.language.isEmpty }),
              tracks.subtitles.allSatisfy({ !$0.label.isEmpty && !$0.language.isEmpty }) else {
            throw HearthPlaybackClientError.malformedResponse
        }
        let audioHandles = Set(tracks.audio.map(\.handle))
        let subtitleHandles = Set(tracks.subtitles.map(\.handle))
        guard tracks.selection.audio.requested == "automatic"
                || (tracks.selection.audio.requested != "off"
                    && validPlaybackID(tracks.selection.audio.requested)),
              tracks.selection.audio.active.map(audioHandles.contains) ?? true,
              ["automatic", "off"].contains(tracks.selection.subtitle.requested)
                || validPlaybackID(tracks.selection.subtitle.requested),
              tracks.selection.subtitle.active.map(subtitleHandles.contains) ?? true else {
            throw HearthPlaybackClientError.malformedResponse
        }
        let audio = tracks.audio.map {
            HearthPlaybackTrack(handle: $0.handle, kind: .audio, label: $0.label,
                                 language: $0.language, delivery: nil)
        }
        let subtitles = try tracks.subtitles.map { track in
            let delivery: HearthPlaybackTrack.Delivery?
            switch track.delivery?.kind {
            case "embedded": delivery = .embedded
            case "sidecar":
                guard let raw = track.delivery?.url, let format = track.delivery?.format,
                      let expires = track.delivery?.expiresAt,
                      let url = resolved(raw, relativeTo: baseURL), AddonClient.acceptsAddonURL(url) else {
                    throw HearthPlaybackClientError.malformedResponse
                }
                delivery = .sidecar(url: url, format: format,
                                    expiresAt: Date(timeIntervalSince1970: Double(expires) / 1_000))
            case nil: delivery = nil
            default: throw HearthPlaybackClientError.malformedResponse
            }
            return HearthPlaybackTrack(handle: track.handle, kind: .subtitle, label: track.label,
                                        language: track.language, delivery: delivery)
        }
        return HearthPlaybackTracks(
            audio: audio, subtitles: subtitles,
            audioSelection: HearthPlaybackTrackChoice(
                requested: tracks.selection.audio.requested, active: tracks.selection.audio.active,
                fallback: tracks.selection.audio.fallback
            ),
            subtitleSelection: HearthPlaybackTrackChoice(
                requested: tracks.selection.subtitle.requested, active: tracks.selection.subtitle.active,
                fallback: tracks.selection.subtitle.fallback
            )
        )
    }

    private func resolved(_ raw: String, relativeTo baseURL: URL) -> URL? {
        URL(string: raw, relativeTo: baseURL)?.absoluteURL
    }

    private func validPlaybackID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { $0 <= 0x7f }
    }
}
