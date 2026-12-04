import XCTest
@testable import PeachTVPlus

/// `PlexMovieDetailViewModel` / `PlexActorTitlesViewModel` avec sources factices (aucun réseau).
@MainActor
final class PlexMovieDetailViewModelTests: XCTestCase {

    // MARK: Doublures

    private final class FakeSource: PlexMovieSource, @unchecked Sendable {
        var detail: (item: PlexItem, cast: [PlexPerson])?
        var libs: [PlexLibrary] = [PlexLibrary(id: "1", title: "Films", type: .movie),
                                   PlexLibrary(id: "2", title: "Séries", type: .show)]
        var actorResult: [PlexItem] = []
        var part: PlexMediaPart? = PlexMediaPart(key: "/library/parts/9/1/file.mp4", container: "mp4")
        var failure: Error?
        var reporter = FakeReporter()
        var actorLibrariesSeen: [String] = []

        func movieDetail(ratingKey: String) async throws -> (item: PlexItem, cast: [PlexPerson])? {
            if let failure { throw failure }
            return detail
        }
        func libraries() async throws -> [PlexLibrary] {
            if let failure { throw failure }
            return libs
        }
        func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async throws -> [PlexItem] {
            if let failure { throw failure }
            actorLibrariesSeen = libraries.map(\.id)
            return actorResult
        }
        func mediaPart(for item: PlexItem) async throws -> PlexMediaPart? {
            if let failure { throw failure }
            return part
        }
        func streamURL(for item: PlexItem) async throws -> URL? {
            part == nil ? nil : URL(string: "https://example.invalid/library/parts/9/1/file.mp4?download=1&X-Plex-Token=SECRET")
        }
        func downloadPartURL(for item: PlexItem) async throws -> URL? {
            try await streamURL(for: item)
        }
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

    private func movie(offset: Int? = nil, duration: Int? = 6_720_000) -> PlexItem {
        PlexItem(ratingKey: "42", type: .movie, title: "Film", year: 2019, thumbPath: "/t/42",
                 artPath: "/a/42", durationMs: duration, viewOffsetMs: offset, viewCount: nil,
                 summary: "  Résumé.  ", rating: 7.84)
    }

    private func person(_ key: String, _ name: String) -> PlexPerson {
        PlexPerson(tagKey: key, tag: name, role: "Rôle", thumbPath: "/p/\(key)")
    }

    private func makeVM(_ source: FakeSource?, item: PlexItem? = nil, vlc: Bool = true,
                        downloader: PlexDownloadEnqueuing? = nil) -> PlexMovieDetailViewModel {
        PlexMovieDetailViewModel(item: item ?? movie(), source: source, serverId: "srv1",
                                 downloader: downloader, vlcAvailable: vlc)
    }

    // MARK: Affichage / chargement

    func testDisplayMapping() {
        let d = PlexMovieDisplay(movie(offset: 90_000))
        XCTAssertEqual(d.year, "2019")
        XCTAssertEqual(d.runtime, "1 h 52 min")
        XCTAssertEqual(d.rating, "7.8")
        XCTAssertEqual(d.summary, "Résumé.")
        XCTAssertNotNil(d.resumeClock)
        XCTAssertNil(PlexMovieDisplay(movie(offset: nil)).resumeClock)
        XCTAssertEqual(PlexMovieDisplay.runtime(ms: 2_700_000), "45 min")
        XCTAssertNil(PlexMovieDisplay.runtime(ms: 0))
    }

    func testLoadExposesCastWithoutDuplicates() async {
        let source = FakeSource()
        source.detail = (movie(), [person("1", "A"), person("2", "B"), person("1", "A")])
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.cast.map(\.tagKey), ["1", "2"])
    }

    func testLoadTokenExpiredIsDistinct() async {
        let source = FakeSource()
        source.failure = PlexError.tokenExpired
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    func testLoadOtherErrorIsError() async {
        let source = FakeSource()
        source.failure = PlexError.http(500)
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .error(PlexError.http(500).frenchMessage))
    }

    func testNoSourceYieldsNoServer() async {
        let vm = makeVM(nil)
        await vm.load()
        XCTAssertEqual(vm.phase, .noServer)
        XCTAssertFalse(vm.canDownload)
    }

    // MARK: Lecture

    func testPlayUsesResumeOffset() async {
        let source = FakeSource()
        let vm = makeVM(source, item: movie(offset: 90_500))
        let outcome = await vm.play()
        guard case .ready(let request) = outcome else { return XCTFail("lecture attendue") }
        XCTAssertEqual(request.startSeconds, 90.5)
        XCTAssertFalse(request.isLive)
        XCTAssertEqual(request.title, "Film")
    }

    func testPlayWithoutOffsetStartsAtBeginning() async {
        let vm = makeVM(FakeSource())
        guard case .ready(let request) = await vm.play() else { return XCTFail("lecture attendue") }
        XCTAssertNil(request.startSeconds)
    }

    func testPlayBlockedWhenVLCRequiredButUnavailable() async {
        let source = FakeSource()
        source.part = PlexMediaPart(key: "/library/parts/9/1/file.mkv", container: "mkv")
        let vm = makeVM(source, vlc: false)
        let outcome = await vm.play()
        XCTAssertEqual(outcome, .blocked(PlexEngineChoice.unsupportedMessage(ext: "mkv") ?? ""))
        XCTAssertNotNil(vm.alertMessage)
    }

    func testPlayAllowedWhenVLCAvailableForMKV() async {
        let source = FakeSource()
        source.part = PlexMediaPart(key: "/library/parts/9/1/file.mkv", container: "mkv")
        guard case .ready = await makeVM(source, vlc: true).play() else { return XCTFail("lecture attendue") }
    }

    func testPlayWithoutFileIsBlocked() async {
        let source = FakeSource()
        source.part = nil
        guard case .blocked = await makeVM(source).play() else { return XCTFail("blocage attendu") }
    }

    func testPlayTokenExpiredSurfacesPhase() async {
        let source = FakeSource()
        source.failure = PlexError.tokenExpired
        let vm = makeVM(source)
        _ = await vm.play()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    // MARK: Progression

    func testProgressReportsPlayingThenStopped() async {
        let source = FakeSource()
        let vm = makeVM(source)
        await vm.playbackProgress(positionSeconds: 30, durationSeconds: 6000)
        await vm.playbackDidStop()
        XCTAssertEqual(source.reporter.calls, [
            .init(key: "42", timeMs: 30_000, durationMs: 6_000_000, state: .playing),
            .init(key: "42", timeMs: 30_000, durationMs: 6_000_000, state: .stopped)
        ])
    }

    func testStopWithoutProgressSendsNothing() async {
        let source = FakeSource()
        await makeVM(source).playbackDidStop()
        XCTAssertTrue(source.reporter.calls.isEmpty)
    }

    func testProgressFallsBackToItemDuration() async {
        let source = FakeSource()
        let vm = makeVM(source)
        await vm.playbackProgress(positionSeconds: 10, durationSeconds: nil)
        XCTAssertEqual(source.reporter.calls.first?.durationMs, 6_720_000)
    }

    // MARK: Téléchargement

    func testDownloadEnqueuesMaskedURLWithoutToken() async {
        let source = FakeSource()
        let dl = FakeDownloader()
        let vm = makeVM(source, downloader: dl)
        let outcome = await vm.download()
        XCTAssertEqual(outcome, .queued)
        XCTAssertEqual(dl.calls.count, 1)
        let call = dl.calls[0]
        XCTAssertEqual(call.key, "plex:srv1:movie:42")
        XCTAssertEqual(call.type, .vod)
        XCTAssertEqual(call.playlistId, PlexDownloadSource.playlistId(serverId: "srv1"))
        XCTAssertEqual(call.ext, "mp4")
        XCTAssertEqual(call.title, "Film")
        XCTAssertFalse(call.maskedURL.contains("SECRET"))     // le jeton n'est jamais persisté
        XCTAssertFalse(call.maskedURL.contains("X-Plex-Token="))
    }

    func testDownloadWithoutDownloaderIsBlocked() async {
        let vm = makeVM(FakeSource(), downloader: nil)
        guard case .blocked = await vm.download() else { return XCTFail("blocage attendu") }
    }

    func testAttachDownloaderThenDownload() async {
        let vm = makeVM(FakeSource(), downloader: nil)
        let dl = FakeDownloader()
        vm.attachDownloader(dl)
        _ = await vm.download()
        XCTAssertEqual(dl.calls.count, 1)
    }

    // MARK: Titres d'un acteur

    func testActorTitlesVMAggregatesAndDedupes() async {
        let source = FakeSource()
        let a = movie()
        let show = PlexItem(ratingKey: "7", type: .show, title: "Série", year: nil, thumbPath: nil, artPath: nil,
                            durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
        let episode = PlexItem(ratingKey: "8", type: .episode, title: "Ép.", year: nil, thumbPath: nil,
                               artPath: nil, durationMs: nil, viewOffsetMs: nil, viewCount: nil,
                               summary: nil, rating: nil)
        source.actorResult = [a, show, a, episode]
        let vm = PlexActorTitlesViewModel(person: person("1", "A"), source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.titles.map(\.ratingKey), ["42", "7"])
        XCTAssertEqual(source.actorLibrariesSeen, ["1", "2"])
    }

    func testActorTitlesEmpty() async {
        let vm = PlexActorTitlesViewModel(person: person("1", "A"), source: FakeSource())
        await vm.load()
        XCTAssertEqual(vm.phase, .empty)
    }

    func testActorTitlesTokenExpiredIsDistinct() async {
        let source = FakeSource()
        source.failure = PlexError.tokenExpired
        let vm = PlexActorTitlesViewModel(person: person("1", "A"), source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    func testActorTitlesNoSource() async {
        let vm = PlexActorTitlesViewModel(person: person("1", "A"), source: nil)
        await vm.load()
        XCTAssertEqual(vm.phase, .noServer)
    }
}
