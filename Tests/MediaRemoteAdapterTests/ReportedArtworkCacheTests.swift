import Foundation
import Testing
@testable import MediaRemoteAdapter

/// The host always gets a track with its cover, whether or not the adapter
/// sent the cover again.
struct ReportedArtworkCacheTests {
    private let cache = ReportedArtworkCache()

    @Test func nothingIsNamedBeforeTheFirstCover() throws {
        #expect(cache.latestDigest == nil)
        _ = cache.completing(try trackInfo(digest: nil, artwork: nil))
        #expect(cache.latestDigest == nil)
    }

    @Test func aCoverLeftOutIsPutBackIn() throws {
        let fullReport = cache.completing(try trackInfo(digest: "first", artwork: "Zmlyc3Q="))
        #expect(fullReport.artworkDataBase64 == "Zmlyc3Q=")
        #expect(cache.latestDigest == "first")

        let shortReport = cache.completing(try trackInfo(digest: "first", artwork: nil))
        #expect(shortReport.artworkDataBase64 == "Zmlyc3Q=")
        #expect(shortReport.title == "One")
    }

    @Test func aTrackWithoutACoverStaysWithoutOne() throws {
        _ = cache.completing(try trackInfo(digest: "first", artwork: "Zmlyc3Q="))
        #expect(cache.completing(try trackInfo(digest: nil, artwork: nil)).artworkDataBase64 == nil)
    }

    @Test func aCoverNeverSeenIsNotReplacedByAnother() throws {
        _ = cache.completing(try trackInfo(digest: "first", artwork: "Zmlyc3Q="))
        #expect(cache.completing(try trackInfo(digest: "second", artwork: nil)).artworkDataBase64 == nil)
        #expect(cache.latestDigest == "first")
    }

    /// The listener reports the next cover while the answer that left out the
    /// one before is on its way.
    @Test func theCoverBeforeTheLatestIsStillPutBackIn() throws {
        _ = cache.completing(try trackInfo(digest: "first", artwork: "Zmlyc3Q="))
        _ = cache.completing(try trackInfo(digest: "second", artwork: "c2Vjb25k"))
        #expect(cache.completing(try trackInfo(digest: "first", artwork: nil)).artworkDataBase64 == "Zmlyc3Q=")
        #expect(cache.latestDigest == "first")
    }

    @Test func onlyTheLastTwoCoversAreKept() throws {
        _ = cache.completing(try trackInfo(digest: "first", artwork: "Zmlyc3Q="))
        _ = cache.completing(try trackInfo(digest: "second", artwork: "c2Vjb25k"))
        _ = cache.completing(try trackInfo(digest: "third", artwork: "dGhpcmQ="))
        #expect(cache.completing(try trackInfo(digest: "first", artwork: nil)).artworkDataBase64 == nil)
        #expect(cache.completing(try trackInfo(digest: "second", artwork: nil)).artworkDataBase64 == "c2Vjb25k")
    }

    private func trackInfo(digest: String?, artwork: String?) throws -> TrackInfo {
        let payload: [String: Any] = [
            "title": "One",
            "artworkDigest": digest ?? NSNull(),
            "artworkDataBase64": artwork ?? NSNull(),
        ]
        return try JSONDecoder().decode(TrackInfo.self, from: JSONSerialization.data(withJSONObject: payload))
    }
}
