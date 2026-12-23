@testable import Den
import DenKit
import Foundation
import Testing

@Suite("Mobile playback settings status")
struct MobilePlaybackStatusTests {
    @Test("series loading keeps a stable Play action without exposing episode selection internals")
    func stableSeriesPlayAction() {
        let loading = MobileDetailPlaybackPresentation.primaryAction(
            mediaType: .tv, selectedEpisode: nil, isResolving: false
        )
        #expect(loading.title == "Play")
        #expect(!loading.isEnabled)
        #expect(!loading.accessibilityHint.localizedCaseInsensitiveContains("select"))

        let ready = MobileDetailPlaybackPresentation.primaryAction(
            mediaType: .tv, selectedEpisode: EpisodeCoord(season: 2, episode: 3), isResolving: false
        )
        #expect(ready.title == loading.title)
        #expect(ready.isEnabled)

        let resolving = MobileDetailPlaybackPresentation.primaryAction(
            mediaType: .tv, selectedEpisode: EpisodeCoord(season: 2, episode: 3), isResolving: true
        )
        #expect(resolving.title == loading.title)
        #expect(!resolving.isEnabled)

        let resume = MobileDetailPlaybackPresentation.primaryAction(
            mediaType: .tv, selectedEpisode: EpisodeCoord(season: 2, episode: 3),
            isResolving: false, isResuming: true
        )
        #expect(resume.title == "Resume")
        #expect(resume.isEnabled)
    }

    @Test("a season exposes one stateful seen action for empty, partial, and complete progress")
    func seasonSeenAction() {
        let empty = MobileDetailPlaybackPresentation.seasonSeenAction(progress: [])
        #expect(!empty.isSeen)
        #expect(empty.accessibilityLabel == "Mark Season Seen")

        let partial = MobileDetailPlaybackPresentation.seasonSeenAction(progress: [1, 0.4, 0])
        #expect(!partial.isSeen)
        #expect(partial.symbol == "checkmark")

        let complete = MobileDetailPlaybackPresentation.seasonSeenAction(progress: [1, 0.95, 1])
        #expect(complete.isSeen)
        #expect(complete.symbol == "eye.fill")
        #expect(complete.accessibilityLabel == "Mark Season Unwatched")
    }

    @Test("series dispatch and controls require the exact selected episode")
    @MainActor
    func exactCoordinates() {
        let series = item(1396, .tv, "Breaking Bad")
        let selected = EpisodeCoord(season: 2, episode: 3)
        #expect(!MobilePlaybackModel.hasExactDispatchCoordinates(item: series, episode: nil))
        #expect(MobilePlaybackModel.hasExactDispatchCoordinates(item: series, episode: selected))
        #expect(MobilePlaybackModel.hasExactDispatchCoordinates(item: item(550, .movie, "Fight Club"), episode: nil))
        #expect(!MobilePlaybackModel.hasExactDispatchCoordinates(
            item: item(550, .movie, "Fight Club"), episode: selected
        ))
        #expect(MobilePlaybackModel.matches(
            .init(identifier: series.identifier, title: series.title, season: 2, episode: 3),
            item: series, episode: selected
        ))
        #expect(!MobilePlaybackModel.matches(
            .init(identifier: series.identifier, title: series.title, season: 2, episode: 4),
            item: series, episode: selected
        ))
        #expect(!MobilePlaybackModel.matches(
            .init(identifier: series.identifier, title: series.title, season: 2, episode: 3),
            item: series, episode: nil
        ))
    }

    @Test("availability is honest and grammatical")
    func availability() {
        #expect(MobilePlaybackStatus.availability(0) == "None")
        #expect(MobilePlaybackStatus.availability(1) == "1 available")
        #expect(MobilePlaybackStatus.availability(3) == "3 available")
        #expect(MobilePlaybackStatus.availability(3, locale: Locale(identifier: "es")) == "3 disponibles")
        #expect(MobilePlaybackStatus.availability(3, locale: Locale(identifier: "sv")) == "3 tillgängliga")
    }

    @Test("runtime labels honor the selected profile locale and preserve custom profile names")
    func runtimeLocalization() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")

        #expect(MobileSection.home.title(locale: spanish) == "Inicio")
        #expect(MobileSection.watchlist.title(locale: spanish) == "Mi lista")
        #expect(MobileLocalization.string("Mystery", locale: spanish) == "Misterio")
        #expect(MobileLocalization.string("Filters", locale: spanish) == "Filtros")
        #expect(AppLocalization.profileName("Owner", defaultKey: "Owner", locale: spanish) == "Propietario")
        #expect(AppLocalization.profileName("Kids", defaultKey: "Kids", locale: spanish) == "Niños")
        #expect(AppLocalization.profileName("Familia", defaultKey: "Owner", locale: spanish) == "Familia")
        #expect(MobileLocalization.string("Owner profile", locale: swedish) == "Ägarprofil")

        #expect(MobileLocalization.shelfTitle(.fixed("shelf.continue_watching", "Continue Watching"), locale: spanish)
                == "Seguir viendo")
        #expect(MobileLocalization.shelfTitle(.fixed("shelf.watchlist", "Watchlist"), locale: spanish) == "Mi lista")
        #expect(MobileLocalization.shelfTitle(.fixed("shelf.trending_week", "Trending This Week"), locale: spanish)
                == "Tendencias de esta semana")
        #expect(MobileLocalization.shelfTitle(.fixed("shelf.new_releases", "New Releases"), locale: spanish)
                == "Nuevos lanzamientos")
        #expect(MobileLocalization.shelfTitle(.fixed("shelf.upcoming", "Upcoming"), locale: spanish) == "Próximamente")
        #expect(MobileLocalization.shelfTitle(
            .becauseWatched("Dune"), locale: spanish
        )
                == "Porque viste Dune")
        #expect(MobileLocalization.shelfTitle(
            .becauseWatchlisted("Dune"), locale: swedish
        )
                == "Eftersom du lade till Dune i Min lista")
        #expect(MobileLocalization.shelfTitle(
            .person("more_from", name: "Denis Villeneuve", watchedTitle: "Dune"),
            locale: spanish
        )
                == "Más de Denis Villeneuve — porque viste Dune")
        #expect(MobileLocalization.shelfTitle(
            .person("starring", name: "Rebecca Ferguson", watchedTitle: "Dune"),
            locale: swedish
        )
                == "Med Rebecca Ferguson — eftersom du tittade på Dune")
        #expect(MobileLocalization.shelfTitle(
            .person("created_by", name: "Vince Gilligan"), locale: spanish
        ) == "Creado por Vince Gilligan")
        #expect(MobileLocalization.shelfTitle(
            .person("written_by", name: "Greta Gerwig"), locale: swedish
        ) == "Skriven av Greta Gerwig")
        #expect(MobileLocalization.shelfTitle(.becauseGenre("Mystery"), locale: spanish)
                == "Porque ves Misterio")
        #expect(MobileLocalization.shelfTitle(
            ShelfHeading(id: "atlas.catalog.new_on", arguments: ["service": "Netflix"],
                         fallback: "New on Netflix"), locale: spanish
        ) == "Novedades en Netflix")
        #expect(MobileLocalization.shelfTitle(
            ShelfHeading(id: "atlas.catalog.popular_on",
                         arguments: ["service": "SVT Play", "media_type": "tv", "names_media_type": "true"],
                         fallback: "Popular on SVT Play Series"), locale: swedish
        ) == "Serier: Populärt på SVT Play")

        for (source, expected) in [
            ("Continue Watching", "Fortsätt titta"),
            ("Watchlist", "Min lista"),
            ("Trending This Week", "Trendigt den här veckan"),
            ("New Releases", "Nya släpp"),
            ("Top Rated Series", "Topprankade serier"),
            ("Upcoming", "Kommande"),
        ] {
            let ids = [
                "Continue Watching": "shelf.continue_watching", "Watchlist": "shelf.watchlist",
                "Trending This Week": "shelf.trending_week", "New Releases": "shelf.new_releases",
                "Top Rated Series": "shelf.top_rated_series", "Upcoming": "shelf.upcoming",
            ]
            #expect(MobileLocalization.shelfTitle(.fixed(ids[source]!, source), locale: swedish) == expected)
        }

        #expect(MobileLocalization.shelfTitle(.category(
            "genre", label: "Action", mediaType: .movie, namesMediaType: true, fallback: "Action Movies"
        ), locale: spanish)
                == "Películas de Acción")
        #expect(MobileLocalization.shelfTitle(.category(
            "decade", label: "1980", mediaType: .tv, value: "1980", namesMediaType: true,
            fallback: "1980s Series"
        ), locale: spanish)
                == "Series de los años 1980")
        #expect(MobileLocalization.shelfTitle(.category(
            "country", label: "Spanish", mediaType: .movie, value: "ES", namesMediaType: true,
            fallback: "Spanish Movies"
        ), locale: spanish)
                == "Películas de España")
        #expect(MobileLocalization.shelfTitle(
            .category("recipe", label: "Heist", mediaType: .movie, namesMediaType: true,
                      fallback: "Heist Movies"), locale: spanish
        ) == "Películas de Atracos")
        #expect(MobileLocalization.shelfTitle(
            .category("recipe", label: "Nordic Noir", mediaType: .tv,
                      fallback: "Nordic Noir"), locale: spanish
        ) == "Novela negra nórdica")
        #expect(MobileLocalization.shelfTitle(
            .category("service_sort", label: "Most Popular", mediaType: .tv, namesMediaType: true,
                      fallback: "Most Popular Series"), locale: spanish
        ) == "Series más populares")
        #expect(MobileLocalization.shelfTitle(.verbatim("Watchlist"), locale: spanish) == "Watchlist")
        #expect(MobileLocalization.shelfTitle(
            ShelfHeading(id: "external.with_media_type",
                         arguments: ["label": "Cine O'Clock", "media_type": "movie"],
                         fallback: "Cine O'Clock Movies"), locale: spanish
        ) == "Películas de Cine O'Clock")
        #expect(AppLocalization.posterCaption("Series · Mystery", locale: spanish) == "Series · Misterio")
        #expect(AppLocalization.posterCaption("Series", locale: spanish) == "Series")
        #expect(AppLocalization.seasons(4, locale: spanish) == "4 temporadas")
        #expect(AppLocalization.episodes(1, locale: swedish) == "1 avsnitt")
    }

    @Test("JustWatch captions follow the selected profile language")
    func justWatchCredits() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")
        #expect(AppLocalization.justWatchCredit(locale: spanish) == "Disponibilidad de transmisión por JustWatch")
        #expect(AppLocalization.justWatchCredit(locale: swedish) == "Streamingtillgänglighet från JustWatch")
        #expect(
            AppLocalization.justWatchCredit(withMovieOfTheNight: true, locale: spanish)
                == "Disponibilidad de transmisión por JustWatch y Movie of the Night"
        )
        #expect(
            AppLocalization.justWatchCredit(withMovieOfTheNight: true, locale: swedish)
                == "Streamingtillgänglighet från JustWatch och Movie of the Night"
        )
    }

    @Test("counts and default profile names are worded from numbers and keys, in the profile's language")
    func sharedCountAndProfileWording() {
        #expect(AppLocalization.seasons(1, locale: Locale(identifier: "es")) == "1 temporada")
        #expect(AppLocalization.seasons(2, locale: Locale(identifier: "sv")) == "2 säsonger")
        #expect(AppLocalization.episodes(3, locale: Locale(identifier: "es")) == "3 episodios")
        #expect(AppLocalization.profileName("", defaultKey: "Kid", locale: Locale(identifier: "sv")) == "Barn")
    }

    @Test("target names are display-safe and have a neutral fallback")
    func targetNames() {
        #expect(MobilePlaybackStatus.targetName(device(name: "  Living room  ")) == "Living room")
        #expect(MobilePlaybackStatus.targetName(device(name: "  ")) == "Linked TV")
        #expect(MobilePlaybackStatus.targetName(device(name: nil)) == "Linked TV")
    }

    @Test("the exact episode receipt is legible")
    func content() {
        #expect(MobilePlaybackStatus.content(title: " Severance ", season: 2, episode: 3) == "Severance · S2 E3")
        #expect(MobilePlaybackStatus.content(title: "Film", season: nil, episode: nil) == "Film")
        #expect(MobilePlaybackStatus.content(title: " ", season: nil, episode: nil) == "Untitled")
    }

    private func device(name: String?) -> LibraryDeviceDirectory.Device {
        .init(id: "0011223344556677", name: name, kind: "tv", seen: nil, controlVersion: 1)
    }

    private func item(_ id: Int, _ type: MediaType, _ title: String) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, type), title: title, overview: "", posterPath: nil,
                  backdropPath: nil, voteAverage: 0, releaseDate: nil)
    }
}
