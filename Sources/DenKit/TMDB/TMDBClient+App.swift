import Foundation

extension TMDBClient {
    /// The TMDB client both Apple apps build. The region is required here: a client without one drops the service
    /// filter from every provider-scoped `discover`, asks for US release dates and picks the US certification, so
    /// a client that forgets it looks right and answers for the wrong country.
    ///
    /// `watchRegion` is the profile's chosen region (nil = none chosen), read live per request so a change in
    /// Settings applies at once. With none chosen the device's region stands in, as on Den Web.
    public static func app( // swiftlint:disable:this function_parameter_count
        httpClient: any HTTPClient,
        apiKey: @escaping @Sendable () -> String,
        watchRegion: @escaping @Sendable () -> String?,
        language: @escaping @Sendable () -> InterfaceLanguage,
        edge: URL?,
        member: @escaping @Sendable () -> LibraryWire.Keys?,
        metadataCache: TitleMetadataCacheClient,
        discoveryPolicy: AtlasPolicyScope? = nil,
        deviceRegion: @escaping @Sendable () -> String? = { Locale.current.region?.identifier }
    ) -> TMDBClient {
        TMDBClient(
            httpClient: httpClient, apiKey: apiKey,
            region: { effectiveWatchRegion(watchRegion(), device: deviceRegion()) },
            language: language, edge: edge, member: member, metadataCache: metadataCache,
            discoveryPolicy: discoveryPolicy
        )
    }

    /// The region TMDB is asked for: the chosen one, else the device's, uppercased as TMDB expects.
    public static func effectiveWatchRegion(_ chosen: String?, device: String?) -> String? {
        let code = (chosen?.isEmpty == false ? chosen : device)?.uppercased()
        return code?.isEmpty == false ? code : nil
    }
}
