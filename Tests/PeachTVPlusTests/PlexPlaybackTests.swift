import XCTest
@testable import PeachTVPlus

/// Requête de lecture Plex, choix du moteur, identifiant client et report de progression.
final class PlexPlaybackTests: XCTestCase {

    private func item(offset: Int?, duration: Int? = 7_200_000) -> PlexItem {
        PlexItem(ratingKey: "10", type: .movie, title: "Film A", year: nil, thumbPath: nil, artPath: nil,
                 durationMs: duration, viewOffsetMs: offset, viewCount: nil, summary: nil, rating: nil)
    }

    private let url = URL(string: "https://h.plex.direct:32400/library/parts/42/file.mp4")!

    // MARK: Requête de lecture

    func testRequestResumesAtViewOffset() {
        let request = PlexPlaybackURLBuilder.request(for: item(offset: 90_500), url: url)
        XCTAssertEqual(request.startSeconds, 90.5)
        XCTAssertEqual(request.title, "Film A")
        XCTAssertFalse(request.isLive)
        XCTAssertEqual(request.url, url)
    }

    func testRequestStartsAtBeginningWithoutOffset() {
        XCTAssertNil(PlexPlaybackURLBuilder.request(for: item(offset: nil), url: url).startSeconds)
        XCTAssertNil(PlexPlaybackURLBuilder.request(for: item(offset: 0), url: url).startSeconds)
        XCTAssertNil(PlexPlaybackURLBuilder.request(for: item(offset: 7_200_000), url: url).startSeconds)
    }

    // MARK: Moteur

    func testEngineChoiceMkvPrefersVLC() {
        XCTAssertEqual(PlexEngineChoice.preferred(for: "mkv", vlcAvailable: true), .vlc)
        XCTAssertEqual(PlexEngineChoice.preferred(for: "MKV", vlcAvailable: true), .vlc)
        XCTAssertEqual(PlexEngineChoice.preferred(for: "ts", vlcAvailable: true), .vlc)
        XCTAssertEqual(PlexEngineChoice.preferred(for: nil, vlcAvailable: true), .vlc)
    }

    func testEngineChoiceMp4UsesAVPlayer() {
        XCTAssertEqual(PlexEngineChoice.preferred(for: "mp4", vlcAvailable: true), .avPlayer)
        XCTAssertEqual(PlexEngineChoice.preferred(for: ".M4V", vlcAvailable: false), .avPlayer)
        XCTAssertEqual(PlexEngineChoice.preferred(for: "mov", vlcAvailable: false), .avPlayer)
    }

    func testMkvWithoutVLCReturnsUnsupportedMessage() {   // Review Focus #4
        XCTAssertNotNil(PlexEngineChoice.unsupportedMessage(ext: "mkv"))
        XCTAssertNotNil(PlexEngineChoice.playbackIssue(ext: "mkv", vlcAvailable: false))
        XCTAssertTrue(PlexEngineChoice.unsupportedMessage(ext: "mkv")?.contains("MKV") == true)
    }

    func testNoMessageWhenVLCAvailableOrAVPlayerFormat() {
        XCTAssertNil(PlexEngineChoice.playbackIssue(ext: "mkv", vlcAvailable: true))
        XCTAssertNil(PlexEngineChoice.unsupportedMessage(ext: "mp4"))
        XCTAssertNil(PlexEngineChoice.playbackIssue(ext: "mp4", vlcAvailable: false))
    }

    // MARK: Identifiant client

    func testClientIdentifierStableAcrossCalls() {
        XCTAssertEqual(PlexClientIdentifier.current, PlexClientIdentifier.current)
        XCTAssertFalse(PlexClientIdentifier.current.isEmpty)
    }

    func testClientIdentifierPersistedAndReused() throws {
        let suite = "PlexPlaybackTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PlexClientIdentifier.resolve(in: defaults)
        let second = PlexClientIdentifier.resolve(in: defaults)
        XCTAssertEqual(first, second)
        XCTAssertNotNil(UUID(uuidString: first))
    }

    // MARK: Report de progression

    func testReporterThrottlesPlayingButNotPauseOrStop() async {
        let api = FakePlexAPI()
        let clock = ClockBox()
        let reporter = PlexProgressReporter(api: api, minInterval: 10, now: { clock.value })

        await reporter.report(ratingKey: "10", timeMs: 0, durationMs: 1000, state: .playing)       // envoyé
        clock.value = 3
        await reporter.report(ratingKey: "10", timeMs: 3000, durationMs: 1000, state: .playing)    // throttlé
        clock.value = 11
        await reporter.report(ratingKey: "10", timeMs: 11000, durationMs: 1000, state: .playing)   // envoyé
        clock.value = 12
        await reporter.report(ratingKey: "10", timeMs: 12000, durationMs: 1000, state: .paused)    // toujours
        clock.value = 13
        await reporter.report(ratingKey: "10", timeMs: 13000, durationMs: 1000, state: .stopped)   // toujours

        XCTAssertEqual(api.timelineCalls.map { $0.timeMs }, [0, 11000, 12000, 13000])
        XCTAssertEqual(api.timelineCalls.map { $0.state }, [.playing, .playing, .paused, .stopped])
    }

    func testReporterDoesNotThrottleAcrossItems() async {
        let api = FakePlexAPI()
        let clock = ClockBox()
        let reporter = PlexProgressReporter(api: api, minInterval: 10, now: { clock.value })
        await reporter.report(ratingKey: "10", timeMs: 0, durationMs: 1000, state: .playing)
        clock.value = 1
        await reporter.report(ratingKey: "11", timeMs: 0, durationMs: 1000, state: .playing)
        XCTAssertEqual(api.timelineCalls.map { $0.ratingKey }, ["10", "11"])
    }
}

private final class ClockBox: @unchecked Sendable {
    var value: TimeInterval = 0
}
