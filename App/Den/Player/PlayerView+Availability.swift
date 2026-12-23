import DenKit
import SwiftUI

/// What the player says while a source is being prepared, and when nothing could be delivered. The decisions are the
/// shared session's (`PlaybackSession.ticketAnswered`, `tryAnother`, `EndReason.isTitleUnavailable`); this only shows
/// them.
extension PlayerView {
    /// The line over the picture while the current source's ticket is still preparing. A reported percentage when
    /// there is one; never "0%", which read as a broken counter through minutes of a wait that was going nowhere.
    func preparingNotice(_ preparing: SourceAvailability.Preparing) -> some View {
        playerNotice(preparing.percent.map { Text("Preparing source… \($0)%") }
                     ?? Text("Getting the source ready… no progress yet"))
            .accessibilityIdentifier("player_preparing")
    }

    /// "Try another source" / "Cancel" once a preparation has shown no progress for a while. An alert, because the
    /// player is a UIKit controller that owns focus and a SwiftUI overlay above it never receives it. Menu is
    /// Cancel, which closes the player, so the alert can't be dismissed into a wait nobody chose.
    var preparingActionsBinding: Binding<Bool> {
        Binding(get: { model?.preparing?.offersActions == true }, set: { _ in })
    }

    /// The title-level end state: every source this play had was tried and none could be delivered. Leads to the
    /// Sources list, which says each source's readiness, and to the Watchlist, so the viewer can come back to it.
    func unavailableOverlay() -> some View {
        let listed = mediaID.map { app.library.isInWatchlist($0) } ?? true
        return ContentUnavailableView {
            Label {
                if let title {
                    Text("\(title) isn’t available to play right now")
                } else {
                    Text("Not available to play right now")
                }
            } icon: {
                Image(systemName: "play.slash")
            }
        } actions: {
            if let mediaID {
                Button("Choose a source") {
                    dismiss()
                    router.push(SourcesRoute(identifier: mediaID, season: seasonNumber, episode: episodeNumber))
                }
                .accessibilityIdentifier("player_choose_source")
                if !listed {
                    Button("Add to Watchlist") { Task { await addToWatchlist(mediaID) } }
                        .accessibilityIdentifier("player_add_to_watchlist")
                }
            }
            Button("Back") { dismiss() }.accessibilityIdentifier("player_back_button")
        }
        .accessibilityIdentifier("player_unavailable")
    }

    /// The series for an episode play (what a Watchlist holds), else the title's own item.
    private func addToWatchlist(_ id: MediaIdentifier) async {
        let fetched = seriesItem == nil ? try? await app.discovery.detail(id).detail : nil
        guard let item = seriesItem ?? fetched?.asItem else { return }
        await app.library.setWatchlist(item, listed: true)
    }
}
