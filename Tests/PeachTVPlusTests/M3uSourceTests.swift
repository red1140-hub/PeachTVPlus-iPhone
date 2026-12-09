import XCTest
@testable import PeachTVPlus

/// Faux téléchargeur : renvoie des entrées fixes (ou une erreur) et compte les appels.
final class FakeM3uFetcher: M3uFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var result: Result<[M3uEntry], M3uError>
    init(_ result: Result<[M3uEntry], M3uError>) { self.result = result }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func fetch(link: String) async throws -> [M3uEntry] {
        lock.lock(); _calls += 1; lock.unlock()
        return try result.get()
    }
}

@MainActor
final class M3uSourceTests: XCTestCase {

    private let link = "https://ex.com/get.php?token=SECRET123"
    private let xtream = XtreamCredentials(serverUrl: "http://a.com", username: "u", password: "p")

    private func entries(_ n: Int = 2) -> [M3uEntry] {
        (1...n).map { M3uEntry(name: "Chaîne \($0)", logo: nil, group: n > 1 && $0 == 1 ? "G" : nil,
                               url: "https://s.com/\($0).ts") }
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: Table d'URLs

    func testTableReplaceClearAndEpoch() {
        let t = M3uStreamTable()
        XCTAssertTrue(t.isEmpty)
        let e0 = t.currentEpoch
        XCTAssertTrue(t.replace(with: ["a": "http://x/1"], ifEpoch: e0))
        XCTAssertEqual(t.url(for: "a"), "http://x/1")
        XCTAssertNotNil(t.lastLoadedAt)
        t.clear()
        XCTAssertTrue(t.isEmpty)
        XCTAssertNil(t.lastLoadedAt)
        // Un téléchargement parti avant le clear() ne peut plus écrire.
        XCTAssertFalse(t.replace(with: ["a": "http://x/1"], ifEpoch: e0))
        XCTAssertTrue(t.isEmpty)
    }

    // MARK: M3uSource

    private func makeSource(_ fetcher: FakeM3uFetcher, table: M3uStreamTable,
                            link: String?, now: @escaping () -> Date = { Date() }) -> M3uSource {
        M3uSource(client: fetcher, table: table, activeLink: { link }, now: now)
    }

    func testStreamURLReloadsLazilyWhenTableIsEmpty() async throws {
        let fetcher = FakeM3uFetcher(.success(entries()))
        let table = M3uStreamTable()
        let source = makeSource(fetcher, table: table, link: link)
        let id = M3uParser.channelId("https://s.com/2.ts")

        let url = try await source.streamURL(for: id)

        XCTAssertEqual(url.absoluteString, "https://s.com/2.ts")
        XCTAssertEqual(fetcher.calls, 1)
        _ = try await source.streamURL(for: id)          // table remplie → pas de nouveau téléchargement
        XCTAssertEqual(fetcher.calls, 1)
    }

    func testUnknownChannelThrowsChannelNotFound() async throws {
        let fetcher = FakeM3uFetcher(.success(entries()))
        let source = makeSource(fetcher, table: M3uStreamTable(), link: link)
        do {
            _ = try await source.streamURL(for: "m3u_inconnu")
            XCTFail("devait lever channelNotFound")
        } catch let e as M3uError {
            XCTAssertEqual(e, .channelNotFound)
        }
    }

    func testMinIntervalThrottlesNonForcedRefresh() async throws {
        let fetcher = FakeM3uFetcher(.success(entries()))
        var clock = Date(timeIntervalSince1970: 1_000)
        let source = makeSource(fetcher, table: M3uStreamTable(), link: link, now: { clock })

        _ = try await source.refresh(force: false)
        XCTAssertEqual(fetcher.calls, 1)
        clock = clock.addingTimeInterval(10)
        let throttled = try await source.refresh(force: false)
        XCTAssertNil(throttled)                       // < 30 s : ignoré
        XCTAssertEqual(fetcher.calls, 1)
        _ = try await source.refresh(force: true)     // force : pas de délai mini
        XCTAssertEqual(fetcher.calls, 2)
    }

    func testRefreshWithoutActiveM3uLinkDoesNothing() async throws {
        let fetcher = FakeM3uFetcher(.success(entries()))
        let source = makeSource(fetcher, table: M3uStreamTable(), link: nil)
        let result = try await source.refresh(force: true)
        XCTAssertNil(result)
        XCTAssertEqual(fetcher.calls, 0)
    }

    // MARK: Ajout d'une liste (repository)

    private func makeRepo(_ fetcher: FakeM3uFetcher?, catalog: CatalogStore,
                          store: PlaylistStoring = InMemoryPlaylistStore()) -> XtreamRepository {
        XtreamRepository(session: MockURLProtocol.session(), store: store, catalog: catalog,
                         m3uClient: fetcher)
    }

    func testAddM3uSuccessActivatesAndPrefillsDirect() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let fetcher = FakeM3uFetcher(.success(entries()))
        let store = InMemoryPlaylistStore()
        let repo = makeRepo(fetcher, catalog: catalog, store: store)

        let result = await repo.addM3uPlaylist(link: link)

        XCTAssertEqual(result, .success)
        XCTAssertTrue(repo.isM3uActive)
        XCTAssertEqual(repo.activeM3uLink, link)
        XCTAssertEqual(try catalog.categories(type: .live).count, 2)
        XCTAssertEqual(try catalog.liveChannels().count, 2)
        XCTAssertFalse(repo.m3uTable.isEmpty)
        XCTAssertEqual(store.load().items.first?.m3uURL, link)       // persisté (Keychain en prod)
        XCTAssertEqual(fetcher.calls, 1)                              // un SEUL téléchargement
    }

    func testAddM3uDuplicateInvalidEmptyAndNetwork() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let fetcher = FakeM3uFetcher(.success(entries()))
        let repo = makeRepo(fetcher, catalog: catalog)
        _ = await repo.addM3uPlaylist(link: link)

        let dup = await repo.addM3uPlaylist(link: link.uppercased())    // casse insensible
        XCTAssertEqual(dup, .duplicate)
        let invalid = await repo.addM3uPlaylist(link: "ftp://ex.com/a.m3u")
        XCTAssertEqual(invalid, .invalidLink)

        fetcher.result = .failure(.emptyPlaylist)
        let empty = await repo.addM3uPlaylist(link: "https://other.com/a.m3u")
        XCTAssertEqual(empty, .emptyPlaylist)
        fetcher.result = .failure(.http(500))
        let net = await repo.addM3uPlaylist(link: "https://other.com/b.m3u")
        XCTAssertEqual(net, .networkError)
        XCTAssertEqual(repo.playlists.count, 1)                          // rien d'ajouté sur échec
    }

    func testSwitchingAwayFromM3uClearsTheUrlTable() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let repo = makeRepo(FakeM3uFetcher(.success(entries())), catalog: catalog)
        _ = await repo.addM3uPlaylist(link: link)
        XCTAssertFalse(repo.m3uTable.isEmpty)

        repo.addOrActivate(xtream)

        XCTAssertTrue(repo.m3uTable.isEmpty)
        XCTAssertFalse(repo.isM3uActive)
    }

    func testRemovingM3uPlaylistClearsTableAndItsFavorites() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let repo = makeRepo(FakeM3uFetcher(.success(entries())), catalog: catalog)
        _ = await repo.addM3uPlaylist(link: link)
        let id = try XCTUnwrap(repo.activePlaylist?.id)
        try catalog.addFavorite(playlistId: id, contentType: .live, itemId: "m3u_x", name: "A", posterURL: nil)

        repo.removePlaylist(id)

        XCTAssertTrue(repo.m3uTable.isEmpty)
        XCTAssertTrue(try catalog.favorites(playlistId: id, contentType: .live).isEmpty)
        XCTAssertFalse(repo.isLoggedIn)
    }

    func testUpdatePlaylistRefusesM3u() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let repo = makeRepo(FakeM3uFetcher(.success(entries())), catalog: catalog)
        _ = await repo.addM3uPlaylist(link: link)
        let id = try XCTUnwrap(repo.activePlaylist?.id)

        repo.updatePlaylist(oldId: id, to: xtream)

        XCTAssertEqual(repo.activePlaylist?.kind, .m3u)
        XCTAssertEqual(repo.activePlaylist?.m3uURL, link)
    }

    // MARK: GARDE n°1 — liste M3U active ⇒ AUCUN appel Xtream (`player_api`)

    func testActiveM3uPlaylistMakesZeroXtreamApiCalls() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let fetcher = FakeM3uFetcher(.success(entries()))
        let repo = makeRepo(fetcher, catalog: catalog)
        var requests: [String] = []
        MockURLProtocol.handler = { request in
            requests.append(request.url?.absoluteString ?? "")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("[]".utf8))
        }
        _ = await repo.addM3uPlaylist(link: link)
        XCTAssertTrue(repo.isM3uActive)

        // Garde de base : plus d'identifiants Xtream ⇒ plus de fabrique d'URLs.
        XCTAssertNil(repo.activeCredentials)

        // Tous les chemins qui appelleraient `player_api.php` pour Xtream.
        let channel = LiveChannel(id: "m3u_x", name: "A", iconURL: nil, categoryId: nil,
                                  epgChannelId: nil, hasArchive: false)
        _ = try await repo.liveCategories()
        _ = try await repo.liveChannels(categoryId: nil)
        _ = try await repo.vodCategories()
        _ = try await repo.movies(categoryId: nil)
        _ = try await repo.seriesCategories()
        _ = try await repo.seriesList(categoryId: nil)
        _ = await repo.shortEpg(streamId: channel.id)
        _ = await repo.fullEpg(streamId: channel.id)

        // Et la synchro du catalogue (loadInitial/refresh) pour une liste M3U.
        let sync = CatalogSyncService(repository: repo, catalog: catalog,
                                      m3u: M3uSource(client: fetcher, table: repo.m3uTable,
                                                     activeLink: { repo.activeM3uLink }))
        await sync.sync()

        XCTAssertTrue(requests.isEmpty, "aucune requête URLSession Xtream ne doit partir pour une liste M3U")
        XCTAssertNil(sync.lastError)
        XCTAssertEqual(try catalog.liveChannels().count, 2)             // le Direct vient bien du M3U
    }

    func testSyncM3uFailureSurfacesFrenchMessageWithoutSecret() async throws {
        let catalog = try AppDatabase.inMemoryStore()
        let fetcher = FakeM3uFetcher(.success(entries()))
        let repo = makeRepo(fetcher, catalog: catalog)
        _ = await repo.addM3uPlaylist(link: link)
        fetcher.result = .failure(.timeout)
        let sync = CatalogSyncService(repository: repo, catalog: catalog,
                                      m3u: M3uSource(client: fetcher, table: repo.m3uTable,
                                                     activeLink: { repo.activeM3uLink }))

        await sync.sync()

        let message = try XCTUnwrap(sync.lastError)
        XCTAssertTrue(message.contains("Impossible de télécharger"))
        XCTAssertFalse(message.contains("SECRET123"))
        XCTAssertEqual(try catalog.liveChannels().count, 2)             // cache utile non écrasé
    }

    // MARK: Cache Direct (remplacement complet, sans toucher favoris/masquées)

    func testReplaceLiveReplacesChannelsButKeepsFavoritesAndVod() throws {
        let catalog = try AppDatabase.inMemoryStore()
        let old = LiveChannel(id: "old", name: "Vieille", iconURL: nil, categoryId: "c0", epgChannelId: nil, hasArchive: false)
        try catalog.saveCategories([Category(id: "c0", name: "Ancienne", contentType: .live),
                                    Category(id: "v1", name: "Films", contentType: .vod)])
        try catalog.saveLiveChannels([old])
        try catalog.addFavorite(playlistId: "p", contentType: .live, itemId: "old", name: "Vieille", posterURL: nil)

        let m = M3uMapping.map(entries())
        try catalog.replaceLive(categories: m.categories, channels: m.channels)

        XCTAssertEqual(try catalog.liveChannels().map(\.name).sorted(), ["Chaîne 1", "Chaîne 2"])
        XCTAssertFalse(try catalog.categories(type: .live).contains { $0.id == "c0" })
        XCTAssertEqual(try catalog.categories(type: .vod).count, 1)                   // VOD intacte
        XCTAssertEqual(try catalog.favorites(playlistId: "p", contentType: .live).count, 1)   // favoris gardés
    }

    // MARK: Coffre d'identifiants + descriptions

    func testCredentialsVaultExcludesM3uPlaylists() throws {
        let x = Playlist(credentials: xtream)
        let m = try XCTUnwrap(Playlist(m3uLink: link))
        let vault = CredentialsVault()
        vault.set([x, m])
        XCTAssertEqual(vault.credentials(for: x.id), xtream)
        XCTAssertNil(vault.credentials(for: m.id))
    }

    func testNoDescriptionLeaksTheLinkOrStreamUrl() throws {
        let m = try XCTUnwrap(Playlist(m3uLink: link))
        let state = PlaylistState(activeId: m.id, items: [m])
        XCTAssertFalse("\(state)".contains("SECRET123"))
        XCTAssertFalse("\(m)".contains("SECRET123"))
        XCTAssertFalse("\(M3uEntry(name: "A", logo: nil, group: nil, url: link))".contains("SECRET123"))
        XCTAssertEqual(m.displayName, "ex.com")
        XCTAssertEqual(m.originLabel, "https://ex.com")
    }
}
