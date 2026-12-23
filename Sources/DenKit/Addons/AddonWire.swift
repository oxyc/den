import Foundation

/// Stremio Addon Protocol **wire** DTOs — the untrusted JSON shapes, kept apart from `AddonClient`'s request
/// logic (mirroring how `TMDBWire` is split from `TMDBClient`). Everything here is parsed defensively: an addon
/// is hostile input, so optionals are the norm and a missing/odd field degrades rather than throws.
extension AddonClient {
    enum Wire {
        struct HealthDTO: Decodable {
            let status: String?
            let reason: String?
            let detail: String?
        }
        /// den-embed's `/embed` response: `{"vector":[int8×dims],"dims":Int,"model":String}`.
        struct Manifest: Decodable {
            let id: String
            let name: String?
            let version: String?
            let resources: [String]
            let types: [String]?
            let catalogs: [CatalogDeclDTO]?
            /// A Den addon's install id; stock addons have none.
            let denInstallId: String?
            /// A Den addon's source credits. Read entry by entry, so a malformed entry costs that entry, not the manifest.
            let denAttribution: [Attribution]
            /// A Den addon's declared capabilities; nil when absent or not a list of strings (den-spec capabilities-v1
            /// §1), so the id decides as before.
            let denCapabilities: Set<String>?

            enum CodingKeys: String, CodingKey { case id, name, version, resources, types, catalogs, denInstallId, denAttribution, denCapabilities }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                name = try c.decodeIfPresent(String.self, forKey: .name)
                version = try c.decodeIfPresent(String.self, forKey: .version)
                types = try c.decodeIfPresent([String].self, forKey: .types)
                catalogs = try? c.decode([CatalogDeclDTO].self, forKey: .catalogs)
                denInstallId = try? c.decodeIfPresent(String.self, forKey: .denInstallId)
                denCapabilities = (try? c.decodeIfPresent([String].self, forKey: .denCapabilities)).map(Set.init)
                do {
                    denAttribution = try c.decodeIfPresent([AttributionEntry].self, forKey: .denAttribution)?
                        .compactMap(\.attribution) ?? []
                } catch {
                    DenLog.shared.warning(.addon, "manifest denAttribution isn't a list, ignored: \(DenLog.errorClass(error))")
                    denAttribution = []
                }
                // `resources` may be ["stream"] or [{name, types}] — accept both.
                if let simple = try? c.decode([String].self, forKey: .resources) {
                    resources = simple
                } else {
                    let objects = (try? c.decode([ResourceObject].self, forKey: .resources)) ?? []
                    resources = objects.map(\.name)
                }
            }
            struct ResourceObject: Decodable { let name: String }
            struct CatalogDeclDTO: Decodable {
                let type: String
                let id: String
                let name: String?
                let heading: ShelfHeading?
                // Stremio catalog "extra" declarations: the modern `extra: [{name,...}]` or the older
                // `extraSupported: [String]`. We care whether `country` is offered (den-atlas's region-aware
                // rows) and whether `search` is (a searchable catalog Den fuses into text search, ADDON-03).
                let extra: [ExtraDecl]?
                let extraSupported: [String]?
                private func offers(_ name: String) -> Bool {
                    extra?.contains { $0.name == name } == true || extraSupported?.contains(name) == true
                }
                /// Den superset (den-atlas): the TMDB watch-provider id(s) this catalog is for. Lets the app
                /// associate the row with a `WatchService` instead of parsing "Popular on Netflix".
                ///
                /// A LIST because the id is per-country — Prime Video is 119 in most markets but 9 in the US,
                /// and US Paramount+ splits into tiers with their own ids. The manifest is country-agnostic
                /// (it's fetched with no country extra), so one id can't be right everywhere. `denProviderId`
                /// is the older scalar form, kept for an addon that predates the list.
                let denProviderId: Int?
                let denProviderIds: [Int]?
                var serviceIDs: Set<Int> {
                    var out = Set(denProviderIds ?? [])
                    if let denProviderId { out.insert(denProviderId) }
                    return out
                }
                var supportsCountry: Bool { offers("country") }
                var supportsSearch: Bool { offers("search") }
                var supportsSkip: Bool { offers("skip") }
                /// The declared `genre` options — Stremio's one generic single-select facet slot (Cinemeta puts
                /// *years* in it). `extraSupported` can only say the slot exists, never what goes in it, so a
                /// legacy-only manifest yields an empty option list.
                var genreOptions: [String] {
                    extra?.first { $0.name == "genre" }?.options ?? []
                }
                var requiredExtras: [String] {
                    (extra?.filter { $0.isRequired == true }.map(\.name) ?? []) + (extraRequired ?? [])
                }
                let extraRequired: [String]?

                private enum CodingKeys: String, CodingKey {
                    case type, id, name, heading, extra, extraSupported, denProviderId, denProviderIds, extraRequired
                }
                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    type = try values.decode(String.self, forKey: .type)
                    id = try values.decode(String.self, forKey: .id)
                    name = try? values.decodeIfPresent(String.self, forKey: .name)
                    heading = try? values.decodeIfPresent(ShelfHeading.self, forKey: .heading)
                    extra = try? values.decodeIfPresent([ExtraDecl].self, forKey: .extra)
                    extraSupported = try? values.decodeIfPresent([String].self, forKey: .extraSupported)
                    denProviderId = try? values.decodeIfPresent(Int.self, forKey: .denProviderId)
                    denProviderIds = try? values.decodeIfPresent([Int].self, forKey: .denProviderIds)
                    extraRequired = try? values.decodeIfPresent([String].self, forKey: .extraRequired)
                }
            }
            /// `options`/`isRequired`/`optionsLimit` are carried through — two booleans can't drive a filter UI.
            struct ExtraDecl: Decodable {
                let name: String
                let options: [String]?
                let isRequired: Bool?
                let optionsLimit: Int?
            }
        }

        /// One manifest `denAttribution` entry; `attribution` is nil when the entry isn't a statement (not an object, no
        /// non-empty `text`, or a `link`/`url` that isn't a string). Never throws, so the list decodes past it.
        struct AttributionEntry: Decodable {
            let attribution: Attribution?
            enum CodingKeys: String, CodingKey { case text, link, url }
            init(from decoder: any Decoder) {
                do {
                    attribution = try Self.parse(decoder)
                } catch {
                    DenLog.shared.warning(.addon, "manifest denAttribution entry dropped: \(DenLog.errorClass(error))")
                    attribution = nil
                }
            }
            private static func parse(_ decoder: any Decoder) throws -> Attribution {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let text = try c.decode(String.self, forKey: .text)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DecodingError.dataCorruptedError(forKey: .text, in: c, debugDescription: "empty text")
                }
                return Attribution(text: text, link: try c.decodeIfPresent(String.self, forKey: .link),
                                   url: try c.decodeIfPresent(String.self, forKey: .url))
            }
        }

        struct CatalogResponse: Decodable {
            let metas: [MetaItemDTO]

            enum CodingKeys: String, CodingKey { case metas }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                metas = (try? c.decode([MetaItemDTO].self, forKey: .metas)) ?? []
            }
        }
        struct MetaItemDTO: Decodable {
            let id: String?
            let imdbID: String?
            let moviedbID: Int?
            let type: String?
            let name: String?
            let poster: String?
            let releaseInfo: String?
            let year: String?
            let imdbRating: LenientDouble?
            let popularities: Popularities?
            /// When this title lands on (or leaves) the service — den-atlas's `denAt`, Unix SECONDS, on its
            /// `-coming` and `-leaving` charts only.
            ///
            /// Absent rather than null when unknown, and absent from every chart an atlas older than 0.41.0
            /// served — so a missing value says nothing about the chart, only about this one meta. Decoded
            /// through `LenientDouble` rather than as `Int?` on purpose: `metas` is decoded with `try?` over the
            /// whole array, so one meta carrying an unexpected shape here would drop the ENTIRE chart instead of
            /// one date.
            let denAt: LenientDouble?
            enum CodingKeys: String, CodingKey {
                case id, type, name, poster, releaseInfo, year, imdbRating, popularities, denAt
                case imdbID = "imdb_id", moviedbID = "moviedb_id"
            }
            struct Popularities: Decodable { let trakt: Double?; let moviedb: Double? }
            /// A rating an addon may send as a JSON number OR a string ("7.5" or 7.5) — tolerate both so a
            /// numeric rating isn't dropped (a `String`-only field would fail the whole item's decode).
            struct LenientDouble: Decodable {
                let value: Double?
                init(from decoder: any Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    // Ratings arrive as a number OR a string ("5.7") depending on the addon.
                    if let d = try? c.decode(Double.self) {
                        value = d
                    } else if let s = try? c.decode(String.self) {
                        value = Double(s)
                    } else {
                        value = nil
                    }
                }
            }

            func toItem(defaultType: MediaType) -> AddonCatalogItem {
                let mediaType: MediaType = type == "series" ? .tv : (type == "movie" ? .movie : defaultType)
                let imdb = imdbID ?? (id?.hasPrefix("tt") == true ? id : nil)
                // First 4 digits of releaseInfo/year ("2024", "2024–", "2019-2023") → the year.
                let yearStr = (releaseInfo ?? year ?? "").prefix(4)
                return AddonCatalogItem(
                    moviedbID: moviedbID,
                    imdbID: imdb,
                    type: mediaType,
                    name: name ?? "",
                    posterURL: poster.flatMap(URL.init(string:)),
                    year: Int(yearStr),
                    imdbRating: imdbRating?.value,
                    popularity: popularities?.trakt ?? popularities?.moviedb ?? 0,
                    arrivesAt: denAt?.value.map { Date(timeIntervalSince1970: $0) })
            }
        }

        struct StreamResponse: Decodable {
            let streams: [StreamDTO]
            /// A den addon's account of the list; nil when absent or unreadable.
            let den: AnswerDTO?
            let denSourcePresentation: SourcePresentationAdvertisementDTO?

            enum CodingKeys: String, CodingKey { case streams, den, denSourcePresentation }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                streams = try c.decode([StreamDTO].self, forKey: .streams)
                den = try? c.decodeIfPresent(AnswerDTO.self, forKey: .den)
                denSourcePresentation = try? c.decodeIfPresent(
                    SourcePresentationAdvertisementDTO.self, forKey: .denSourcePresentation)
            }
        }
        struct StreamDTO: Decodable {
            let url: String?
            let name: String?
            let title: String?
            /// The modern replacement for `title`. An addon that only sends `description` used to
            /// fall through to `name` (a short label) or a generic "Stream N".
            let description: String?
            let behaviorHints: HintsDTO?
            let attributes: AttributesDTO?
            let denSource: DenSourceDTO?

            func toStream(index: Int, sourcePresentation advertised: Bool = false) -> AddonStream? {
                let parsed: URL? = if let urlString = url, let candidate = URL(string: urlString),
                                      candidate.scheme == "http" || candidate.scheme == "https" {
                    candidate
                } else if advertised, let optionID = denSource?.sourceOptionId, !optionID.isEmpty {
                    URL(string: "https://hearth.invalid/option/\(optionID)")
                } else { nil }
                guard let parsed else { return nil }
                let presentation: SourcePresentation? = if advertised {
                    if name != nil || description != nil {
                        SourcePresentation(name: name, description: description)
                    } else {
                        SourcePresentation(legacyTitle: title)
                    }
                } else {
                    nil
                }
                let control = advertised ? (denSource?.toControl() ?? .unknown) : nil
                var metadata = attributes?.toMetadata()
                if advertised, let media = denSource?.validMedia { metadata = media.merging(into: metadata) }
                // `title` remains the playback label during the coordinated cutover. The picker uses the
                // independent presentation fields above and only falls back to title when both are absent.
                return AddonStream(
                    id: "stream-\(index)", url: parsed,
                    title: title ?? description ?? name ?? "Stream \(index + 1)",
                    behaviorHints: behaviorHints?.toHints() ?? .none,
                    serverMetadata: metadata, presentation: presentation, sourceControl: control)
            }
        }

        /// An addon's optional pre-parsed display `attributes` → `StreamMetadata`, so the app renders
        /// quality badges without parsing titles on-device. Only display fields are read; unknown/absent
        /// values degrade to defaults.
        struct AttributesDTO: Decodable {
            let resolution: String?
            let source: String?
            let codec: String?
            let hdr: Bool?
            let dolbyVision: Bool?
            let hdrFormat: String?
            let audio: String?
            let audioCodec: String?
            let audioChannels: String?
            let atmos: Bool?
            let hardcodedSubs: Bool?
            let threeD: Bool?
            let sizeBytes: Int?
            /// The season pack this release's file came from, when Den Scout knows one and it differs
            /// meaningfully from `sizeBytes`. Absent for a single-file release.
            let packSizeBytes: Int?
            /// Read from the file itself by an addon that probes containers. `probed`
            /// separates "we looked and it has none" from "nobody looked".
            let audioLanguages: [String]?
            let subtitleLanguages: [String]?
            let untaggedAudioTracks: Int?
            let probed: Bool?
            /// The video's frame rate as the probe read it. Absent until a release is probed.
            let frameRate: Double?

            func toMetadata() -> StreamMetadata {
                var meta = StreamMetadata()
                switch resolution {
                case "2160p": meta.resolution = .uhd4k
                case "1080p": meta.resolution = .fullHD1080
                case "720p": meta.resolution = .hd720
                case "480p": meta.resolution = .sd
                default: meta.resolution = .unknown
                }
                meta.videoCodec = codec.flatMap(StreamMetadata.videoCodec(fromTag:))
                meta.isDolbyVision = dolbyVision ?? false
                meta.isHDR = (hdr ?? false) || meta.isDolbyVision
                meta.hdrFormat = hdrFormat.map { String($0.prefix(8)) } // clamp: untrusted addon input
                meta.sourceLabel = Self.sourceLabel(source)
                meta.audio = audio.map { String($0.prefix(16)) } // clamp: it's untrusted addon input
                meta.audioCodec = audioCodec.map { String($0.prefix(12)) }
                meta.audioChannels = audioChannels.map { String($0.prefix(4)) }
                meta.hasAtmos = atmos ?? false
                meta.hasHardcodedSubs = hardcodedSubs ?? false
                meta.is3D = threeD ?? false
                meta.sizeBytes = sizeBytes
                meta.packSizeBytes = packSizeBytes
                meta.wasProbed = probed ?? false
                meta.frameRate = frameRate.flatMap { $0.isFinite && $0 > 0 && $0 <= 240 ? $0 : nil }
                meta.audioLanguages = (audioLanguages ?? []).map { LanguageCatalog.canonical($0) }
                meta.subtitleLanguages = (subtitleLanguages ?? []).map { LanguageCatalog.canonical($0) }
                meta.untaggedAudioTracks = untaggedAudioTracks ?? 0
                return meta
            }

            /// Den Scout's canonical wire tokens are lowercase. Native badges admit only the display-safe
            /// `remux`, `bluray`, `webdl`, `web`, and `hdtv` tokens; comparison is case-insensitive, and
            /// `web-dl` is the one tolerated separator variant because add-ons also send its display spelling.
            /// Rip/junk/unknown classes stay nil, and there is deliberately no general punctuation stripping
            /// that could turn a new wire value into an accepted one by accident.
            private static func sourceLabel(_ source: String?) -> String? {
                // Keep normalization work bounded even when an untrusted add-on sends a pathological value.
                guard let source, source.utf8.count <= 8 else { return nil }
                switch source.lowercased() {
                case "remux": return "REMUX"
                case "bluray": return "BluRay"
                case "webdl", "web-dl": return "WEB-DL"
                case "web": return "WEB"
                case "hdtv": return "HDTV"
                default: return nil
                }
            }
        }
        struct HintsDTO: Decodable {
            let bingeGroup: String?
            let notWebReady: Bool?
            let proxyHeaders: ProxyHeadersDTO?
            let countryAllowlist: [String]?
            let videoHash: String?
            let videoSize: Int?
            let filename: String?
            enum CodingKeys: String, CodingKey {
                case bingeGroup, notWebReady, proxyHeaders
                case countryAllowlist = "countryWhitelist"   // Stremio wire field name
                case videoHash, videoSize, filename
            }
            func toHints() -> BehaviorHints {
                BehaviorHints(bingeGroup: bingeGroup, notWebReady: notWebReady ?? false,
                              proxyHeaders: proxyHeaders?.request?.headers.flatMap(Self.forwardableHeaders),
                              countryAllowlist: countryAllowlist, videoHash: videoHash, videoSize: videoSize,
                              // Clamp: untrusted addon input, and it ends up in a subtitle query string.
                              filename: filename.map { String($0.prefix(255)) })
            }

            /// Headers that describe one hop or one request's framing, not the resource. The player applies
            /// an addon's headers AFTER setting its own `Range` on every read, so a fixed `Range` from the
            /// addon replaces the engine's: every read asks for the same first window, playback starves
            /// after it, and the source looks dead. The rest would mis-frame or re-route the request.
            private static let transportHeaders: Set<String> = [
                "range", "host", "connection", "content-length", "te", "transfer-encoding", "upgrade",
                "keep-alive", "proxy-authorization", "proxy-connection", "trailer",
            ]

            /// The addon's `proxyHeaders` minus transport headers (case-insensitive) and minus any header
            /// whose name or value holds a control character — a CR/LF there would let an addon splice
            /// extra headers into the request. nil when nothing survives.
            static func forwardableHeaders(_ headers: [String: String]) -> [String: String]? {
                let kept = headers.filter { name, value in
                    let normalized = name.trimmingCharacters(in: .whitespaces).lowercased()
                    return !normalized.isEmpty && !transportHeaders.contains(normalized)
                        && !(name + value).unicodeScalars.contains { $0.properties.generalCategory == .control }
                }
                return kept.isEmpty ? nil : kept
            }
        }
        struct ProxyHeadersDTO: Decodable { let request: HeadersDTO? }
        struct HeadersDTO: Decodable { let headers: [String: String]? }

        struct MetaResponse: Decodable {
            let meta: MetaDTO?
            struct MetaDTO: Decodable {
                let links: [LinkDTO]?       // Fusion: links[].trailers = direct URL
                let trailers: [TrailerDTO]? // Stremio: trailers[].source = ytId
            }
            struct LinkDTO: Decodable { let trailers: String? }
            struct TrailerDTO: Decodable { let source: String? }
            /// `asked` is the `/meta` URL as requested. den-reel names its trailer relative to it
            /// (`../../play/<id>.mp4?…`), so an answer relayed to the public never carries the address Reel
            /// listens on; older releases, and other addons, answer an absolute URL, which this leaves as it is.
            func toMeta(asked: URL) -> AddonMeta {
                let direct = (meta?.links ?? []).compactMap(\.trailers)
                    .compactMap { URL(string: $0, relativeTo: asked)?.absoluteURL }
                    .filter { $0.scheme == "http" || $0.scheme == "https" }
                let youtube = (meta?.trailers ?? []).compactMap(\.source).filter { !$0.isEmpty }
                return AddonMeta(directTrailerURLs: direct, youtubeIDs: youtube)
            }
        }

        struct SubtitleResponse: Decodable { let subtitles: [SubtitleDTO] }
        struct SubtitleDTO: Decodable {
            let id: String?
            let url: String
            let lang: String?
            // Den-specific detail (den-subtitles); absent for generic addons.
            let release: String?
            let hd: Bool?
            let hashMatch: Bool?
            let trusted: Bool?
            let downloads: Int?
            let machineTranslated: Bool?
            let aiTranslated: Bool?
            let foreignPartsOnly: Bool?
            let looksDubbed: Bool?
            func toSubtitle() -> AddonSubtitle? {
                // http(s) only — an addon must not hand us a file:// (or other-scheme) URL
                // that we'd then read locally / SSRF. Matches the stream + trailer guards.
                guard let parsed = URL(string: url),
                      parsed.scheme == "http" || parsed.scheme == "https" else { return nil }
                return AddonSubtitle(
                    id: id ?? url, url: parsed, language: lang ?? "und",
                    release: release, hd: hd ?? false, hashMatch: hashMatch ?? false,
                    trusted: trusted ?? false, downloads: downloads ?? 0,
                    // Machine + AI collapse to one "low-quality" flag for display.
                    machineTranslated: (machineTranslated ?? false) || (aiTranslated ?? false),
                    foreignPartsOnly: foreignPartsOnly ?? false,
                    looksDubbed: looksDubbed ?? false)
            }
        }
    }
}
