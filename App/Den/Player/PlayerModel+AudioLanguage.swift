import DenKit
import Foundation

extension PlayerModel {
    /// The source playing has audio only in a language nobody asked for (`TrackAutoPick.foreignOnlyAudio`). An
    /// automatic pick moves on the way it does for a source that fails to open (`PlaybackSession.audioUnsuitable`);
    /// a release the viewer chose themselves plays on. `streamIndex` is the source the report was made for, so one
    /// that arrives after a move to another is dropped.
    func audioIsForeign(_ found: TrackAutoPick.ForeignOnlyAudio, streamIndex: Int) async {
        guard streamIndex == index else { return }
        await apply(playbackSession.audioUnsuitable(), after: "source \(index) opened with \(found.summary)")
    }
}
