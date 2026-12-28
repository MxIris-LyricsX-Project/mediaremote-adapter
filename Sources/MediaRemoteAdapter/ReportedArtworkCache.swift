import Foundation

/// The covers the adapter reported last, by digest.
///
/// A cover is a hundred kilobytes of base64 and changes once a track, while a
/// host polls every second. So a poll names the cover held here, the answer
/// leaves that one out, and it is put back in before the host sees the track.
///
/// The listener and the command process share it: whichever reports a new
/// cover first saves the other from sending it.
final class ReportedArtworkCache {
    /// The latest cover and the one before it: an answer that left out the
    /// earlier one can still be on its way when the listener reports the next.
    private static let capacity = 2

    private struct Entry {
        let digest: String
        let dataBase64: String
    }

    private let lock = NSLock()
    /// Oldest first.
    private var entries: [Entry] = []

    /// The digest of the cover reported last, to name in the next poll.
    var latestDigest: String? {
        lock.lock()
        defer { lock.unlock() }
        return entries.last?.digest
    }

    /// Remembers the cover `trackInfo` came with, or puts back the one that
    /// was left out of it.
    func completing(_ trackInfo: TrackInfo) -> TrackInfo {
        guard let digest = trackInfo.artworkDigest else { return trackInfo }

        lock.lock()
        defer { lock.unlock() }

        guard let dataBase64 = trackInfo.artworkDataBase64 ?? entries.first(where: { $0.digest == digest })?.dataBase64 else {
            return trackInfo
        }
        entries.removeAll { $0.digest == digest }
        entries.append(Entry(digest: digest, dataBase64: dataBase64))
        entries.removeFirst(max(0, entries.count - Self.capacity))

        var completedTrackInfo = trackInfo
        completedTrackInfo.artworkDataBase64 = dataBase64
        return completedTrackInfo
    }
}
