import Foundation

extension PlaybackSession {
    /// The current candidate opened with audio only in a language nobody asked for
    /// (`TrackAutoPick.foreignOnlyAudio`). It is passed over like one that failed to open, but never condemned: the
    /// release is fine, it just isn't for this viewer. Each candidate is judged once per play, so a second report
    /// for one already passed over keeps it playing, as does one the viewer chose (`viewerChosen`). When nothing is left to move to, the first one passed over
    /// is played (a picture in the wrong language beats an error), and once it is playing it stays.
    public mutating func audioUnsuitable() -> Decision {
        guard !viewerChosen.contains(index), !audioSkipped.contains(index) else { return Decision(.open) }
        audioSkipped.append(index)
        if let next = nextReady() { return Decision(.next(next)) }
        if let first = audioSkipped.first, first != index { return Decision(.next(first)) }
        return Decision(.open)
    }
}
