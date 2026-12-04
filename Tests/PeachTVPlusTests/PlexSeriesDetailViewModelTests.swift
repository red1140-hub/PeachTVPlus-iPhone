import XCTest
@testable import PeachTVPlus

/// `PlexSeriesDetailViewModel` avec une source factice (aucun réseau).
@MainActor
final class PlexSeriesDetailViewModelTests: XCTestCase {

    // MARK: Doublures

    private final class FakeSource: PlexSeriesSource, @unchecked Sendable {
        var detail: (item: PlexItem, seasons: [PlexSeason])?
        var episodesBySeason: [String: [PlexEpisode]] = [:]
        var episodeCalls: [String] = []
        var part: PlexMediaPart? = PlexMediaPart(key: "/library/parts/9/1/file.mp4", container: "mp4")
        var failure: Error?
        var episodesFailure: Error?
        var reporter = FakeReporter()
        var playedKeys: [String] = []

        func seriesDetail(ratingKey: String) async throws -> (item: PlexItem, seasons: [PlexSeason])? {
            if let failure { throw failure }
            return detail
        }
        func episodes(seasonRatingKey: String) async throws -> [PlexEpisode] {
            episodeCalls.append(seasonRatingKey)
            if let episodesFailure { throw episodesFailure }
            return episodesBySeason[seasonRatingKey] ?? []
        }
        func movieDetail(ratingKey: String) async throws -> (item: PlexItem, cast: [PlexPerson])? { nil }
        func libraries() async throws -> [PlexLibrary] { [] }
        func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async throws -> [PlexItem] { [] }
        func mediaPart(for item: PlexItem) async throws -> PlexMediaPart? {
            if let failure { throw failure }
            return part
        }
        func streamURL(for item: PlexItem) async throws -> URL? {
            playedKeys.append(item.ratingKey)
            return part == nil ? nil : URL(string: "https://example.invalid/library/parts/9/1/file.mp4?download=1&X-Plex-Token=SECRET")
        }
        func downloadPartURL(for item: PlexItem) async throws -> URL? { try await streamURL(for: item) }
        func imageURL(path: String, width: Int, height: Int) -> URL {
            URL(string: "https://example.invalid\(path)?w=\(width)&h=\(height)")!
        }
        func makeProgressReporter() -> PlexProgressReporting { reporter }
    }

    private final class FakeReporter: PlexProgressReporting, @unchecked Sendable {
        struct Call: Equatable { let key: String; let timeMs: Int; let durationMs: Int; let state: PlexPlaybackState }
        var calls: [Call] = []
        func report(ratingKey: String, timeMs: Int, durationMs: Int, state: PlexPlaybackState) async {
            calls.append(Call(key: ratingKey, timeMs: timeMs, durationMs: durationMs, state: state))
        }
    }

    private final class FakeDownloader: PlexDownloadEnqueuing {
        struct Call { let key: String; let type: ContentType; let playlistId: String
                      let title: String; let maskedURL: String; let ext: String }
        var calls: [Call] = []
        func enqueue(contentKey: String, contentType: ContentType, playlistId: String,
                     title: String, maskedURL: String, ext: String, estimatedBytes: Int64) {
            calls.append(Call(key: contentKey, type: contentType, playlistId: playlistId,
                              title: title, maskedURL: maskedURL, ext: ext))
        }
    }

    private func show() -> PlexItem {
        PlexItem(ratingKey: "7", type: .show, title: "Série", year: 2020, thumbPath: "/t/7", artPath: "/a/7",
                 durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: " Résumé. ", rating: 8.0)
    }

    private func season(_ key: String, _ index: Int) -> PlexSeason {
        PlexSeason(ratingKey: key, index: index, title: "Saison \(index)", thumbPath: nil, episodeCount: 2)
    }

    private func episode(_ key: String, _ index: Int, offset: Int? = nil, views: Int? = nil,
                         duration: Int? = 2_700_000) -> PlexEpisode {
        PlexEpisode(ratingKey: key, index: index, title: "Ép \(index)", durationMs: duration,
                    viewOffsetMs: offset, thumbPath: "/e/\(key)", viewCount: views)
    }

    private func makeSource() -> FakeSource {
        let s = FakeSource()
        s.detail = (show(), [season("s2", 2), season("s1", 1), season("s0", 0)])
        s.episodesBySeason = ["s1": [episode("e2", 2), episode("e1", 1, offset: 600_000)],
                              "s2": [episode("e20", 1)]]
        return s
    }

    private func makeVM(_ source: FakeSource?, vlc: Bool = true,
                        downloader: PlexDownloadEnqueuing? = nil) -> PlexSeriesDetailViewModel {
        PlexSeriesDetailViewModel(item: show(), source: source, serverId: "srv1",
                                  downloader: downloader, vlcAvailable: vlc)
    }

    // MARK: Chargement / affichage

    func testLoadMapsSeriesAndPicksFirstRealSeason() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.seasons.map(\.index), [0, 1, 2])          // triées
        XCTAssertEqual(vm.selectedSeason, 1)                         // pas les « spéciaux » par défaut
        XCTAssertEqual(vm.display.year, "2020")
        XCTAssertEqual(vm.display.summary, "Résumé.")
        XCTAssertEqual(vm.episodes.map(\.ratingKey), ["e1", "e2"])   // triés par numéro
        XCTAssertEqual(vm.episodesPhase, .loaded)
    }

    func testSelectSeasonLoadsItsEpisodes() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        await vm.selectSeason(2)
        XCTAssertEqual(vm.selectedSeason, 2)
        XCTAssertEqual(vm.episodes.map(\.ratingKey), ["e20"])
        XCTAssertEqual(source.episodeCalls, ["s1", "s2"])            // chargement paresseux, saison par saison
    }

    func testSelectUnknownSeasonIsIgnored() async {
        let vm = makeVM(makeSource())
        await vm.load()
        await vm.selectSeason(99)
        XCTAssertEqual(vm.selectedSeason, 1)
    }

    func testEmptySeasonYieldsEmptyPhase() async {
        let source = makeSource()
        source.episodesBySeason["s1"] = []
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.episodesPhase, .empty)
    }

    func testNoSeasonsYieldsEmptyPhase() async {
        let source = makeSource()
        source.detail = (show(), [])
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .empty)
    }

    func testEpisodeResumeOffsetSurfaced() async {
        let vm = makeVM(makeSource())
        await vm.load()
        let e1 = vm.episodes[0]
        let d = vm.display(for: e1)
        XCTAssertEqual(d.resumeClock, TimeFormatting.clock(600))
        XCTAssertEqual(d.progress ?? 0, 600_000.0 / 2_700_000.0, accuracy: 0.0001)
        XCTAssertFalse(d.isWatched)
        XCTAssertNil(vm.display(for: vm.episodes[1]).resumeClock)
        XCTAssertTrue(PlexEpisodeDisplay(episode("x", 3, views: 1)).isWatched)
        XCTAssertFalse(PlexEpisodeDisplay(episode("x", 3, offset: 60_000, views: 1)).isWatched)
    }

    func testLoadTokenExpiredIsDistinct() async {
        let source = makeSource()
        source.failure = PlexError.tokenExpired
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    func testEpisodesTokenExpiredIsDistinct() async {
        let source = makeSource()
        source.episodesFailure = PlexError.tokenExpired
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.episodesPhase, .tokenExpired)
    }

    func testEpisodesOtherErrorIsError() async {
        let source = makeSource()
        source.episodesFailure = PlexError.http(500)
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.episodesPhase, .error(PlexError.http(500).frenchMessage))
    }

    func testNoSourceYieldsNoServer() async {
        let vm = makeVM(nil)
        await vm.load()
        XCTAssertEqual(vm.phase, .noServer)
        XCTAssertFalse(vm.canDownload)
    }

    // MARK: Lecture

    func testPlayEpisodeUsesResumeOffset() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        let outcome = await vm.play(vm.episodes[0])
        guard case .ready(let request) = outcome else { return XCTFail("lecture attendue") }
        XCTAssertEqual(request.startSeconds, 600)
        XCTAssertFalse(request.isLive)
        XCTAssertEqual(source.playedKeys, ["e1"])
    }

    func testPlayEpisodeWithoutOffsetStartsAtBeginning() async {
        let vm = makeVM(makeSource())
        await vm.load()
        guard case .ready(let request) = await vm.play(vm.episodes[1]) else { return XCTFail("lecture attendue") }
        XCTAssertNil(request.startSeconds)
    }

    func testPlayBlockedWhenVLCRequiredButUnavailable() async {
        let source = makeSource()
        source.part = PlexMediaPart(key: "/library/parts/9/1/file.mkv", container: "mkv")
        let vm = makeVM(source, vlc: false)
        await vm.load()
        let outcome = await vm.play(vm.episodes[0])
        XCTAssertEqual(outcome, .blocked(PlexEngineChoice.unsupportedMessage(ext: "mkv") ?? ""))
        XCTAssertNotNil(vm.alertMessage)
    }

    func testPlayTokenExpiredSurfacesPhase() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        source.failure = PlexError.tokenExpired
        _ = await vm.play(vm.episodes[0])
        XCTAssertEqual(vm.episodesPhase, .tokenExpired)
    }

    // MARK: Progression

    func testProgressReportsPlayingThenStoppedForEpisode() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        _ = await vm.play(vm.episodes[0])
        await vm.playbackProgress(positionSeconds: 30, durationSeconds: 2700)
        await vm.playbackDidStop()
        XCTAssertEqual(source.reporter.calls, [
            .init(key: "e1", timeMs: 30_000, durationMs: 2_700_000, state: .playing),
            .init(key: "e1", timeMs: 30_000, durationMs: 2_700_000, state: .stopped)
        ])
    }

    func testStopWithoutProgressSendsNothing() async {
        let source = makeSource()
        let vm = makeVM(source)
        await vm.load()
        _ = await vm.play(vm.episodes[0])
        await vm.playbackDidStop()
        XCTAssertTrue(source.reporter.calls.isEmpty)
    }

    // MARK: Téléchargement

    func testDownloadEnqueuesEpisodeKeyAndSeriesType() async {
        let source = makeSource()
        let dl = FakeDownloader()
        let vm = makeVM(source, downloader: dl)
        await vm.load()
        let outcome = await vm.download(vm.episodes[0])
        XCTAssertEqual(outcome, .queued)
        let call = dl.calls[0]
        XCTAssertEqual(call.key, "plex:srv1:episode:e1")
        XCTAssertEqual(call.type, .series)
        XCTAssertEqual(call.playlistId, PlexDownloadSource.playlistId(serverId: "srv1"))
        XCTAssertEqual(call.title, "Série · S1É1 · Ép 1")
        XCTAssertEqual(call.ext, "mp4")
        XCTAssertFalse(call.maskedURL.contains("SECRET"))
        XCTAssertFalse(call.maskedURL.contains("X-Plex-Token="))
    }

    func testDownloadWithoutDownloaderIsBlocked() async {
        let vm = makeVM(makeSource(), downloader: nil)
        await vm.load()
        guard case .blocked = await vm.download(vm.episodes[0]) else { return XCTFail("blocage attendu") }
    }
}
