import Foundation
import Testing
@testable import MediaRemoteAdapter

/// With an allowlist, the adapter follows the allowed application even while
/// another application holds the system's now playing slot.
///
/// Two stand-in players run: one allowed, one not. The allowed one starts
/// playing, then the other starts on top of it and takes the slot, as a
/// browser tab does over a music player. From there each probe changes one
/// thing and reads what the adapter's `loop`, run with only the allowed
/// application in its allowlist, printed about it.
///
/// These probe the real MediaRemote of this Mac: each one takes the now
/// playing slot for a few seconds. The adapter is only used on macOS 15.4 and
/// later, so they skip themselves on earlier systems.
@Suite(
    .serialized,
    .enabled(if: ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
    ))
)
struct AllowedApplicationTrackingProbes {
    static let allowedBundleIdentifier = "com.mxiris.MediaRemoteAdapterTests.Allowed"
    static let otherBundleIdentifier = "com.mxiris.MediaRemoteAdapterTests.Other"

    /// How long a probe waits for the adapter to report a change.
    static let reportTimeout: TimeInterval = 5

    struct Scenario {
        let allowedPlayer: StandInPlayer
        let otherPlayer: StandInPlayer
        /// Runs with only the allowed application in its allowlist.
        let allowlistedLoop: AdapterProcess
        /// Runs with only the allowed application in its allowlist.
        let allowlistedServer: AdapterProcess
        /// Runs with only the allowed application in its allowlist, reading
        /// only the elected application, as on a system without the
        /// per-player calls.
        let electedApplicationOnlyLoop: AdapterProcess
    }

    @Test func trackChangeOfAllowedApplicationArrives() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.allowedPlayer.play(title: "Allowed Two")

            let report = await scenario.allowlistedLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
                $0.isTrackInformation && $0.title == "Allowed Two"
            }
            #expect(report != nil, "No report of the allowed application's new track; got \(scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex))")
        }
    }

    /// The allowed application's cover comes with its track: the adapter
    /// asks the player for its artwork.
    @Test func coverOfAllowedApplicationArrives() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.allowedPlayer.play(title: "Allowed Two")

            let report = await scenario.allowlistedLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
                $0.isTrackInformation && $0.title == "Allowed Two" && $0.hasArtwork
            }
            #expect(report != nil, "No cover with the allowed application's new track; got \(scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex))")
        }
    }

    @Test func pauseOfAllowedApplicationArrives() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.allowedPlayer.pause()

            let report = await scenario.allowlistedLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
                $0.isTrackInformation && $0.title == "Allowed One" && $0.isPlaying == false
            }
            #expect(report != nil, "No report of the allowed application pausing; got \(scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex))")
        }
    }

    /// The host polls for the current state every second, which is what
    /// recovers a change the loop missed. The answer has to be the allowed
    /// application's, not the elected one's.
    @Test func requestedUpdateReportsAllowedApplication() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            try await scenario.allowedPlayer.pause()
            try scenario.allowlistedServer.requestUpdate()

            let report = await scenario.allowlistedServer.events.waitForElement(timeout: Self.reportTimeout) {
                $0.isTrackInformation && $0.title == "Allowed One" && $0.isPlaying == false
            }
            #expect(report != nil, "The requested update did not report the paused allowed application; got \(scenario.allowlistedServer.events.snapshot)")
        }
    }

    /// The host polls every second, and a cover is a hundred kilobytes of
    /// base64. A poll that names the cover the host holds is answered without
    /// it; one that names another cover, or none, gets the whole cover.
    @Test func requestedUpdateLeavesOutTheCoverTheHostHolds() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let server = scenario.allowlistedServer
            let fullReport = try await answer(from: server, knownArtworkDigest: nil, waitingForCover: true)
            let artworkDigest = try #require(fullReport.artworkDigest, "The answer does not name its cover: \(fullReport.payload.keys.sorted())")

            let shortReport = try await answer(from: server, knownArtworkDigest: artworkDigest)
            #expect(!shortReport.hasArtwork, "The cover the host holds was sent again")
            #expect(shortReport.artworkDigest == artworkDigest)
            #expect(shortReport.title == "Allowed One")
            #expect(shortReport.isPlaying == true)

            let reportForAnotherCover = try await answer(from: server, knownArtworkDigest: "another cover")
            #expect(reportForAnotherCover.hasArtwork, "The host holds another cover and did not get this one")
            let reportForNoCover = try await answer(from: server, knownArtworkDigest: nil)
            #expect(reportForNoCover.hasArtwork, "The host holds no cover and did not get this one")
        }
    }

    /// The host's side of the same: the controller names the cover it was
    /// sent, and every track it delivers still has its cover.
    @Test func polledTracksKeepTheirCover() async throws {
        let environment = try ProbeEnvironment()
        defer { environment.removeTemporaryFiles() }

        let player = try await StandInPlayer(bundleIdentifier: Self.allowedBundleIdentifier, environment: environment)
        defer { player.terminate() }
        try await player.play(title: "Allowed One")

        let controller = MediaController(
            bundleIdentifiers: [Self.allowedBundleIdentifier],
            libraryPath: environment.adapterLibrary.path
        )
        defer { controller.stopListening() }
        let reports = CollectedLines<TrackInfo>()
        controller.onTrackInfoReceived = { trackInfo, _ in
            if let trackInfo { reports.append(trackInfo) }
        }

        #expect(controller.updatePlayerStateArguments == [])
        var firstReportWithCover: TrackInfo?
        for _ in 0 ..< 10 where firstReportWithCover == nil {
            controller.updatePlayerState()
            firstReportWithCover = await reports.waitForElement(timeout: 1) { $0.artworkDataBase64 != nil }
        }
        let artworkDataBase64 = try #require(firstReportWithCover?.artworkDataBase64, "The cover never arrived; got \(reports.snapshot.count) reports")
        let artworkDigest = try #require(firstReportWithCover?.artworkDigest)
        #expect(controller.updatePlayerStateArguments == [artworkDigest])

        for _ in 0 ..< 3 {
            let startIndex = reports.snapshot.count
            controller.updatePlayerState()
            let report = await reports.waitForNextElement(after: startIndex, timeout: Self.reportTimeout)
            #expect(report?.title == "Allowed One")
            #expect(report?.artworkDataBase64 == artworkDataBase64)
        }
    }

    @Test func stoppingAllowedApplicationClearsIt() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.allowedPlayer.stop()

            let report = await scenario.allowlistedLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
                $0.clearsPlayback
            }
            #expect(report != nil, "No report of the allowed application stopping; got \(scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex))")
        }
    }

    /// After a stop clears the host, the host stops polling, so the allowed
    /// application playing again has to arrive by itself.
    @Test func allowedApplicationPlayingAgainAfterStopArrives() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            try await scenario.allowedPlayer.stop()
            let clearReport = await scenario.allowlistedLoop.events.waitForElement(timeout: Self.reportTimeout) {
                $0.clearsPlayback
            }
            try #require(clearReport != nil, "The stop was not reported; got \(scenario.allowlistedLoop.events.snapshot)")

            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.allowedPlayer.play(title: "Allowed Three")

            let report = await scenario.allowlistedLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
                $0.isTrackInformation && $0.title == "Allowed Three" && $0.isPlaying == true
            }
            #expect(report != nil, "Playing again after the stop was not reported; got \(scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex))")
        }
    }

    /// An allowed application that registers with MediaRemote only after the
    /// loop started, while another one holds the slot, is still followed.
    @Test func allowedApplicationStartingAfterTheLoopArrives() async throws {
        let environment = try ProbeEnvironment()
        defer { environment.removeTemporaryFiles() }

        let otherPlayer = try await StandInPlayer(bundleIdentifier: Self.otherBundleIdentifier, environment: environment)
        defer { otherPlayer.terminate() }
        try await otherPlayer.play(title: "Other One")

        let allowlistedLoop = try AdapterProcess(mode: .loop, allowedBundleIdentifiers: [Self.allowedBundleIdentifier], environment: environment)
        defer { allowlistedLoop.terminate() }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let allowedPlayer = try await StandInPlayer(bundleIdentifier: Self.allowedBundleIdentifier, environment: environment)
        defer { allowedPlayer.terminate() }
        try await allowedPlayer.play(title: "Allowed One")

        let report = await allowlistedLoop.events.waitForElement(timeout: Self.reportTimeout) {
            $0.isTrackInformation && $0.title == "Allowed One" && $0.isPlaying == true
        }
        #expect(report != nil, "The allowed application that started later was not reported; got \(allowlistedLoop.events.snapshot)")
    }

    /// The other application pausing, changing track and stopping must not
    /// reach a host that only allows the allowed one — before, its playback
    /// state went through unfiltered and its stop cleared the allowed track.
    @Test func otherApplicationDoesNotReachAllowlistedHost() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let startIndex = scenario.allowlistedLoop.events.snapshot.count
            try await scenario.otherPlayer.pause()
            try await scenario.otherPlayer.play(title: "Other Two")
            try await scenario.otherPlayer.stop()
            try await Task.sleep(nanoseconds: 2_000_000_000)

            let foreignEvents = scenario.allowlistedLoop.events.snapshot.dropFirst(startIndex).filter { event in
                !(event.bundleIdentifier == Self.allowedBundleIdentifier && !event.clearsPlayback)
            }
            #expect(foreignEvents.isEmpty, "Events not about the allowed application: \(Array(foreignEvents))")
        }
    }

    /// Where the per-player calls are missing, the adapter can only report
    /// the elected application, and has to keep everything about it from a
    /// host whose allowlist does not include it — before, its playback state
    /// and its empty information went through and cleared the host.
    @Test func otherApplicationDoesNotReachAllowlistedHostReadingOnlyTheElectedApplication() async throws {
        try await withOtherApplicationHoldingNowPlaying { scenario in
            let electedApplicationOnlyLoop = scenario.electedApplicationOnlyLoop
            let startIndex = electedApplicationOnlyLoop.events.snapshot.count
            try await scenario.otherPlayer.pause()
            try await scenario.otherPlayer.play(title: "Other Two")
            try await scenario.otherPlayer.stop()
            try await Task.sleep(nanoseconds: 2_000_000_000)

            let foreignEvents = electedApplicationOnlyLoop.events.snapshot.dropFirst(startIndex).filter { event in
                !(event.bundleIdentifier == Self.allowedBundleIdentifier && !event.clearsPlayback)
            }
            #expect(foreignEvents.isEmpty, "Events not about the allowed application: \(Array(foreignEvents))")
        }
    }

    /// Without an allowlist the adapter reports the elected application. A
    /// player that only changes its playing state, as browser media sessions
    /// do on pause, must still reach the host as track information that says
    /// it paused.
    @Test func pauseWithoutInformationChangeArrivesWithoutAllowlist() async throws {
        let environment = try ProbeEnvironment()
        defer { environment.removeTemporaryFiles() }

        let player = try await StandInPlayer(bundleIdentifier: Self.allowedBundleIdentifier, environment: environment)
        defer { player.terminate() }
        let unfilteredLoop = try AdapterProcess(mode: .loop, allowedBundleIdentifiers: [], environment: environment)
        defer { unfilteredLoop.terminate() }

        try await player.play(title: "Allowed One")
        let playingReport = await unfilteredLoop.events.waitForElement(timeout: Self.reportTimeout) {
            $0.isTrackInformation && $0.title == "Allowed One" && $0.isPlaying == true
        }
        try #require(playingReport != nil, "The player never reached the adapter; got \(unfilteredLoop.events.snapshot)")

        let startIndex = unfilteredLoop.events.snapshot.count
        try await player.pauseStateOnly()

        let report = await unfilteredLoop.events.waitForElement(after: startIndex, timeout: Self.reportTimeout) {
            $0.isTrackInformation && $0.title == "Allowed One" && $0.isPlaying == false
        }
        #expect(report != nil, "No track information saying the player paused; got \(unfilteredLoop.events.snapshot.dropFirst(startIndex))")
    }

    /// The answer to a poll of `server`. With `waitingForCover` it polls again
    /// until one comes with a cover: the first read of a player can come back
    /// before its cover.
    ///
    /// Takes no closure: Swift 6.4 gives a closure in a probe the name of one
    /// that `#expect` expands to, and then fails to compile the probe.
    private func answer(
        from server: AdapterProcess,
        knownArtworkDigest: String?,
        waitingForCover: Bool = false
    ) async throws -> AdapterEvent {
        for _ in 0 ..< 10 {
            let startIndex = server.events.snapshot.count
            try server.requestUpdate(knownArtworkDigest: knownArtworkDigest)
            let report = await server.events.waitForElement(after: startIndex, timeout: 2) { $0.isTrackInformation }
            if let report, report.hasArtwork || !waitingForCover {
                return report
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        throw ProbeError.timedOut("No matching answer to update_player_state; got \(server.events.snapshot)")
    }

    /// Starts both players and the adapter, has the allowed application play
    /// "Allowed One" and the other one play "Other One" on top of it, checks
    /// that the other one took the now playing slot, then runs `body`.
    private func withOtherApplicationHoldingNowPlaying(_ body: (Scenario) async throws -> Void) async throws {
        let environment = try ProbeEnvironment()
        defer { environment.removeTemporaryFiles() }

        let allowedPlayer = try await StandInPlayer(bundleIdentifier: Self.allowedBundleIdentifier, environment: environment)
        defer { allowedPlayer.terminate() }
        let otherPlayer = try await StandInPlayer(bundleIdentifier: Self.otherBundleIdentifier, environment: environment)
        defer { otherPlayer.terminate() }

        let allowlistedLoop = try AdapterProcess(mode: .loop, allowedBundleIdentifiers: [Self.allowedBundleIdentifier], environment: environment)
        defer { allowlistedLoop.terminate() }
        let allowlistedServer = try AdapterProcess(mode: .serve, allowedBundleIdentifiers: [Self.allowedBundleIdentifier], environment: environment)
        defer { allowlistedServer.terminate() }
        let electedApplicationOnlyLoop = try AdapterProcess(
            mode: .loop,
            allowedBundleIdentifiers: [Self.allowedBundleIdentifier],
            environmentVariables: ["MEDIAREMOTEADAPTER_elected_application_only": "1"],
            environment: environment
        )
        defer { electedApplicationOnlyLoop.terminate() }
        // Reports whichever application holds the slot, to tell when the
        // other one has taken it.
        let unfilteredLoop = try AdapterProcess(mode: .loop, allowedBundleIdentifiers: [], environment: environment)
        defer { unfilteredLoop.terminate() }

        try await allowedPlayer.play(title: "Allowed One")
        let allowedReport = await allowlistedLoop.events.waitForElement(timeout: Self.reportTimeout) {
            $0.isTrackInformation && $0.title == "Allowed One"
        }
        try #require(allowedReport != nil, "The allowed stand-in never reached the adapter; got \(allowlistedLoop.events.snapshot)")

        try await otherPlayer.play(title: "Other One")
        let otherHoldsNowPlaying = await unfilteredLoop.events.waitForElement(timeout: Self.reportTimeout) {
            $0.isTrackInformation && $0.title == "Other One"
        }
        try #require(otherHoldsNowPlaying != nil, "The other stand-in never took the now playing slot; got \(unfilteredLoop.events.snapshot)")

        try await body(Scenario(
            allowedPlayer: allowedPlayer,
            otherPlayer: otherPlayer,
            allowlistedLoop: allowlistedLoop,
            allowlistedServer: allowlistedServer,
            electedApplicationOnlyLoop: electedApplicationOnlyLoop
        ))
    }
}
