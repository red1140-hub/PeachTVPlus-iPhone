import XCTest
@testable import PeachTVPlus

/// Lot G — pagination incrémentale + lectures/écritures hors main actor. Base mémoire, sans réseau
/// réel (URLProtocol factice pour la synchro).

// MARK: - Logique pure de pagination

final class PagedListTests: XCTestCase {

    private struct Row: Identifiable, Equatable { let id: String }
    private func rows(_ range: Range<Int>) -> [Row] { range.map { Row(id: "r\($0)") } }

    func testFirstPageThenNextPageMergesInOrderWithoutDuplicates() throws {
        var list = PagedList<Row>(pageSize: 4)
        let t1 = try XCTUnwrap(list.beginLoad())
        XCTAssertEqual(t1.offset, 0)
        XCTAssertEqual(list.finishLoad(t1, page: rows(0..<4)), 4)
        XCTAssertTrue(list.hasMore)

        let t2 = try XCTUnwrap(list.beginLoad())
        XCTAssertEqual(t2.offset, 4)
        // chevauchement volontaire (r3 déjà vu) : pas de doublon, ordre d'arrivée conservé
        XCTAssertEqual(list.finishLoad(t2, page: rows(3..<7)), 3)
        XCTAssertEqual(list.items.map(\.id), ["r0", "r1", "r2", "r3", "r4", "r5", "r6"])
        XCTAssertEqual(list.nextOffset, 8)          // offset = lignes BRUTES lues, doublons compris
    }

    func testShortPageEndsTheList() throws {
        var list = PagedList<Row>(pageSize: 4)
        let t = try XCTUnwrap(list.beginLoad())
        list.finishLoad(t, page: rows(0..<3))
        XCTAssertFalse(list.hasMore)
        XCTAssertNil(list.beginLoad(), "plus de page après une page courte")
    }

    func testExactMultipleNeedsOneMoreEmptyPageToEnd() throws {
        var list = PagedList<Row>(pageSize: 2)
        let seed = try XCTUnwrap(list.beginLoad())
        list.finishLoad(seed, page: rows(0..<2))
        XCTAssertTrue(list.hasMore)
        let t = try XCTUnwrap(list.beginLoad())
        XCTAssertEqual(list.finishLoad(t, page: []), 0)
        XCTAssertFalse(list.hasMore)
    }

    func testOnlyOneLoadInFlight() throws {
        var list = PagedList<Row>(pageSize: 4)
        XCTAssertNotNil(list.beginLoad())
        XCTAssertNil(list.beginLoad(), "une seule lecture à la fois")
    }

    func testStaleTicketIsIgnoredAfterReset() throws {
        var list = PagedList<Row>(pageSize: 4)
        let old = try XCTUnwrap(list.beginLoad())
        list.reset()                                   // changement de catégorie
        let fresh = try XCTUnwrap(list.beginLoad())
        XCTAssertNil(list.finishLoad(old, page: rows(0..<4)), "résultat arrivé en retard : ignoré")
        XCTAssertTrue(list.items.isEmpty)
        XCTAssertEqual(list.finishLoad(fresh, page: rows(10..<12)), 2)
        XCTAssertEqual(list.items.map(\.id), ["r10", "r11"])
    }

    func testGenerationNeverRestartsAfterReset() {
        var list = PagedList<Row>(pageSize: 4)
        let g0 = list.generation
        list.reset(pageSize: 10)
        XCTAssertGreaterThan(list.generation, g0)
        XCTAssertEqual(list.pageSize, 10)
    }

    func testFailKeepsPositionSoRetryRereadsSamePage() throws {
        var list = PagedList<Row>(pageSize: 4)
        let seed = try XCTUnwrap(list.beginLoad())
        list.finishLoad(seed, page: rows(0..<4))
        let t = try XCTUnwrap(list.beginLoad())
        list.failLoad(t)
        XCTAssertTrue(list.hasMore)
        let retry = try XCTUnwrap(list.beginLoad())
        XCTAssertEqual(retry.offset, 4)
        XCTAssertEqual(list.items.count, 4)
    }

    func testFilterDoesNotShiftOffsetAndCountsOnlyAddedItems() throws {
        var list = PagedList<Row>(pageSize: 4)
        let t = try XCTUnwrap(list.beginLoad())
        // 4 lignes brutes, 3 masquées → 1 affichée, mais la page suivante commence bien à 4
        let added = list.finishLoad(t, page: rows(0..<4), include: { $0.id == "r2" })
        XCTAssertEqual(added, 1)
        XCTAssertEqual(list.nextOffset, 4)
        XCTAssertTrue(list.hasMore)
    }

    func testRemoveAllKeepsOffset() throws {
        var list = PagedList<Row>(pageSize: 4)
        let seed = try XCTUnwrap(list.beginLoad())
        list.finishLoad(seed, page: rows(0..<4))
        list.removeAll { $0.id == "r1" }
        XCTAssertEqual(list.items.map(\.id), ["r0", "r2", "r3"])
        XCTAssertEqual(list.nextOffset, 4)
    }

    func testReplaceAllIsCompleteAndStopsPaging() throws {
        var list = PagedList<Row>(pageSize: 2)
        list.replaceAll(rows(0..<5) + rows(0..<2))      // 5 uniques même si > pageSize
        XCTAssertEqual(list.items.count, 5)
        XCTAssertFalse(list.hasMore)
        XCTAssertNil(list.beginLoad())
    }

    func testShouldLoadMoreOnlyInTailWindowEvenInMultiColumnGrid() throws {
        var list = PagedList<Row>(pageSize: 10, prefetchDistance: 3)
        let seed = try XCTUnwrap(list.beginLoad())
        list.finishLoad(seed, page: rows(0..<10))
        XCTAssertFalse(list.shouldLoadMore(whenAppearing: "r0"))
        XCTAssertFalse(list.shouldLoadMore(whenAppearing: "r6"))
        // sur une grille à plusieurs colonnes le tout dernier item n'est pas forcément le 1er à
        // apparaître : toute la fenêtre de queue déclenche
        XCTAssertTrue(list.shouldLoadMore(whenAppearing: "r7"))
        XCTAssertTrue(list.shouldLoadMore(whenAppearing: "r9"))
        _ = list.beginLoad()
        XCTAssertFalse(list.shouldLoadMore(whenAppearing: "r9"), "pas de 2e déclenchement pendant une lecture")
    }

    func testNoTriggerOnceListIsComplete() throws {
        var list = PagedList<Row>(pageSize: 10)
        let seed = try XCTUnwrap(list.beginLoad())
        list.finishLoad(seed, page: rows(0..<3))
        XCTAssertFalse(list.shouldLoadMore(whenAppearing: "r2"))
    }

    func testResultCountLabel() {
        XCTAssertEqual(ResultCountLabel.text(0), "Aucun résultat")
        XCTAssertEqual(ResultCountLabel.text(1), "1 résultat")
        XCTAssertTrue(ResultCountLabel.text(5).hasSuffix("5 résultats"))
    }
}

// MARK: - CatalogStore : offset/limit, comptes, lots, lecture hors main

final class CatalogStorePagingTests: XCTestCase {

    private func movie(_ id: String, _ name: String, cat: String = "c1") -> Movie {
        Movie(id: id, name: name, posterURL: nil, categoryId: cat, containerExtension: "mp4", rating: nil)
    }

    func testPagesWalkTheWholeCategoryWithoutDuplicateEvenWithIdenticalNames() throws {
        let store = try AppDatabase.inMemoryStore()
        // 25 films, tous du même nom : sans ordre total, offset/limit pourrait dupliquer/omettre.
        try store.saveMovies((0..<25).map { movie("m\($0)", "Même titre") }
                             + [movie("x", "Autre", cat: "c2")])
        var seen: [String] = []
        var offset = 0
        while true {
            let page = try store.movies(categoryId: "c1", limit: 10, offset: offset)
            seen += page.map(\.id)
            offset += page.count
            if page.count < 10 { break }
        }
        XCTAssertEqual(seen.count, 25)
        XCTAssertEqual(Set(seen).count, 25)
        // même ordre si on relit
        XCTAssertEqual(seen, try store.movies(categoryId: "c1", limit: 100, offset: 0).map(\.id))
    }

    func testCountsAreScopedByCategory() throws {
        let store = try AppDatabase.inMemoryStore()
        try store.saveMovies([movie("1", "A"), movie("2", "B"), movie("3", "C", cat: "c2")])
        try store.saveSeries([Series(id: "s1", name: "S", posterURL: nil, categoryId: "c1", rating: nil)])
        try store.saveLiveChannels([LiveChannel(id: "l1", name: "L", iconURL: nil, categoryId: "c1",
                                                epgChannelId: nil, hasArchive: false)])
        XCTAssertEqual(try store.movieCount(), 3)
        XCTAssertEqual(try store.movieCount(categoryId: "c1"), 2)
        XCTAssertEqual(try store.seriesCount(categoryId: "c1"), 1)
        XCTAssertEqual(try store.liveChannelCount(categoryId: "nope"), 0)
        XCTAssertEqual(try store.liveChannelCount(), 1)
    }

    func testBatchedSaveWritesEverythingAcrossSeveralTransactions() throws {
        let store = try AppDatabase.inMemoryStore()
        let all = (0..<23).map { movie("m\($0)", String(format: "F%02d", $0)) }
        try store.saveMovies(all, batchSize: 5)          // 5 lots (5+5+5+5+3)
        XCTAssertEqual(try store.movieCount(), 23)
        try store.saveMovies([], batchSize: 5)           // vide : aucun lot, pas d'erreur
        XCTAssertEqual(try store.movieCount(), 23)
    }

    func testChunksHelper() {
        XCTAssertEqual(CatalogStore.chunks([Int](), size: 3).count, 0)
        XCTAssertEqual(CatalogStore.chunks(Array(0..<7), size: 3).map { Array($0) }, [[0, 1, 2], [3, 4, 5], [6]])
        XCTAssertEqual(CatalogStore.chunks([1, 2], size: 0).count, 2)       // taille invalide → 1
    }

    func testOffMainReadReturnsSameDataAsSynchronousRead() async throws {
        let store = try AppDatabase.inMemoryStore()
        try store.saveMovies((0..<12).map { movie("m\($0)", String(format: "F%02d", $0)) })
        let viaTask = try await store.offMain { try $0.movies(limit: 5, offset: 5) }
        XCTAssertEqual(viaTask, try store.movies(limit: 5, offset: 5))
    }

    func testOffMainPropagatesErrors() async throws {
        struct Boom: Error {}
        let store = try AppDatabase.inMemoryStore()
        do {
            _ = try await store.offMain { _ -> Int in throw Boom() }
            XCTFail("l'erreur doit remonter à l'appelant")
        } catch is Boom {
            // attendu
        }
    }
}

// MARK: - Synchro Xtream : écriture par lots hors main actor

@MainActor
final class CatalogSyncOffMainTests: XCTestCase {

    private let cred = XtreamCredentials(serverUrl: "http://a.com", username: "u", password: "p")

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func respond(failSeries: Bool, movieCount: Int) {
        let movies = "[" + (0..<movieCount).map {
            #"{"stream_id":\#($0),"name":"Film \#($0)","category_id":"1"}"#
        }.joined(separator: ",") + "]"
        MockURLProtocol.handler = { request in
            let query = request.url?.query ?? ""
            func ok(_ json: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                 Data(json.utf8))
            }
            if query.contains("action=get_series") && !query.contains("categories"), failSeries {
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!,
                        Data("x".utf8))
            }
            if query.contains("get_live_categories") { return ok(#"[{"category_id":"9","category_name":"Live"}]"#) }
            if query.contains("get_vod_categories") { return ok(#"[{"category_id":"1","category_name":"VOD"}]"#) }
            if query.contains("get_series_categories") { return ok(#"[{"category_id":"2","category_name":"Ser"}]"#) }
            if query.contains("get_live_streams") { return ok(#"[{"stream_id":7,"name":"Chaîne","category_id":"9"}]"#) }
            if query.contains("get_vod_streams") { return ok(movies) }
            if query.contains("get_series") { return ok(#"[{"series_id":3,"name":"Série","category_id":"2"}]"#) }
            return ok("[]")
        }
    }

    private func makeSync(_ catalog: CatalogStore) -> CatalogSyncService {
        let repo = XtreamRepository(session: MockURLProtocol.session(),
                                    store: InMemoryPlaylistStore(), catalog: catalog)
        repo.addOrActivate(cred)
        return CatalogSyncService(repository: repo, catalog: catalog)
    }

    func testSyncWritesEverythingInBatchesIncludingMoreThanOneBatch() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        respond(failSeries: false, movieCount: CatalogStore.syncBatchSize + 150)   // > 1 lot
        let sync = makeSync(catalog)

        await sync.sync()

        XCTAssertNil(sync.lastError)
        XCTAssertNotNil(sync.lastSyncedAt)
        XCTAssertEqual(try catalog.movieCount(), CatalogStore.syncBatchSize + 150)
        XCTAssertEqual(try catalog.seriesCount(), 1)
        XCTAssertEqual(try catalog.liveChannelCount(), 1)
        XCTAssertEqual(try catalog.categories(type: .vod).count, 1)
    }

    func testFailedSyncWritesNothingAndKeepsCategoriesEmptySoScreensRetry() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        respond(failSeries: true, movieCount: 10)
        let sync = makeSync(catalog)

        await sync.sync()

        XCTAssertNotNil(sync.lastError)                       // vraie cause remontée
        XCTAssertEqual(try catalog.movieCount(), 0)           // rien d'écrit sur échec
        XCTAssertTrue(try catalog.categories(type: .vod).isEmpty)
    }
}
