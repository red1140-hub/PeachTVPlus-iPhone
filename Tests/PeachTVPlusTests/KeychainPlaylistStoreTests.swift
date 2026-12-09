import XCTest
@testable import PeachTVPlus

/// Round-trip du store multi-listes chiffré (Keychain). Service **unique par test** pour
/// l'isolation ; nettoyage en `tearDown`. (Le Keychain fonctionne sur simulateur iOS en CI.)
final class KeychainPlaylistStoreTests: XCTestCase {

    private var store: KeychainPlaylistStore!

    override func setUp() {
        super.setUp()
        store = KeychainPlaylistStore(keychain: KeychainStore(service: "test.\(UUID().uuidString)"))
    }

    override func tearDown() {
        store.clear()
        store = nil
        super.tearDown()
    }

    private func cred(_ host: String) -> XtreamCredentials {
        XtreamCredentials(serverUrl: "http://\(host)", username: "u", password: "p")
    }

    func testEmptyWhenNothingStored() {
        XCTAssertEqual(store.load(), .empty)
    }

    func testSaveThenLoadRoundTrip() {
        let a = Playlist(credentials: cred("a.com"))
        let b = Playlist(credentials: cred("b.com"))
        let state = PlaylistState(activeId: b.id, items: [a, b])

        store.save(state)
        let reloaded = store.load()

        XCTAssertEqual(reloaded.items.map(\.id), [a.id, b.id])
        XCTAssertEqual(reloaded.activeId, b.id)
        XCTAssertEqual(reloaded.active?.credentials, b.credentials) // mot de passe bien restauré
    }

    func testClearRemovesBlob() {
        store.save(PlaylistState(activeId: nil, items: [Playlist(credentials: cred("a.com"))]))
        XCTAssertFalse(store.load().items.isEmpty)
        store.clear()
        XCTAssertEqual(store.load(), .empty)
    }

    func testStaleActiveIdFallsBackToFirst() {
        let a = Playlist(credentials: cred("a.com"))
        // activeId ne désigne aucune liste présente → à la relecture, repli sur la première.
        store.save(PlaylistState(activeId: "id-fantome", items: [a]))
        XCTAssertEqual(store.load().activeId, a.id)
    }

    // MARK: - Source M3U (lien) — rétro-compatibilité du blob

    /// RÉTRO-COMPAT : un blob écrit AVANT la source M3U (sans `type`/`m3uUrl`/`id`) doit se
    /// décoder tel quel. Sinon il serait vu « corrompu » et EFFACÉ = perte des listes Xtream.
    func testLegacyBlobWithoutM3uKeysStillDecodesAndIsNotWiped() throws {
        let keychain = KeychainStore(service: "test.\(UUID().uuidString)")
        let legacyStore = KeychainPlaylistStore(keychain: keychain)
        defer { legacyStore.clear() }
        let a = Playlist(credentials: cred("a.com"))
        let legacyJSON = """
        {"activeId":"\(a.id)","items":[{"serverUrl":"http://a.com","username":"u","password":"p"}]}
        """
        try keychain.set(Data(legacyJSON.utf8), account: "xtream_playlists_v2")

        let state = legacyStore.load()

        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items[0].kind, .xtream)
        XCTAssertNil(state.items[0].m3uURL)
        XCTAssertEqual(state.items[0].credentials, cred("a.com"))
        XCTAssertEqual(state.activeId, a.id)
        // Le blob est toujours là (non effacé) : une 2e lecture donne le même résultat.
        XCTAssertEqual(legacyStore.load().items.count, 1)
    }

    func testM3uRoundTripKeepsLinkIdAndKindAlongsideXtream() throws {
        let x = Playlist(credentials: cred("a.com"))
        let link = "https://ex.com/get.php?token=SECRET123"
        let m = try XCTUnwrap(Playlist(m3uLink: link))
        store.save(PlaylistState(activeId: m.id, items: [x, m]))

        let reloaded = store.load()

        XCTAssertEqual(reloaded.items.map(\.id), [x.id, m.id])
        XCTAssertEqual(reloaded.activeId, m.id)
        XCTAssertEqual(reloaded.items[0].kind, .xtream)
        XCTAssertEqual(reloaded.items[1].kind, .m3u)
        XCTAssertEqual(reloaded.items[1].m3uURL, link)
        XCTAssertEqual(reloaded.items[1].credentials.serverUrl, "https://ex.com")   // gabarit d'affichage
        XCTAssertEqual(reloaded.items[1].credentials.password, "")
        XCTAssertTrue(m.id.hasPrefix("m3u-"))
    }

    func testM3uEntryWithoutLinkIsIgnoredWithoutWipingOthers() throws {
        let keychain = KeychainStore(service: "test.\(UUID().uuidString)")
        let s = KeychainPlaylistStore(keychain: keychain)
        defer { s.clear() }
        let json = """
        {"activeId":null,"items":[
          {"serverUrl":"https://ex.com","username":"ex.com","password":"","type":"m3u","id":"m3u-1"},
          {"serverUrl":"http://a.com","username":"u","password":"p"}]}
        """
        try keychain.set(Data(json.utf8), account: "xtream_playlists_v2")

        let state = s.load()

        XCTAssertEqual(state.items.count, 1)           // M3U sans lien ignorée, Xtream conservée
        XCTAssertEqual(state.items[0].kind, .xtream)
    }

    func testXtreamBlobStaysFreeOfM3uKeys() throws {
        // Pas de clé nouvelle écrite pour une liste Xtream (blob identique à l'ancien format).
        let keychain = KeychainStore(service: "test.\(UUID().uuidString)")
        let s = KeychainPlaylistStore(keychain: keychain)
        defer { s.clear() }
        s.save(PlaylistState(activeId: nil, items: [Playlist(credentials: cred("a.com"))]))
        let raw = try XCTUnwrap(try keychain.get(account: "xtream_playlists_v2"))
        let text = String(decoding: raw, as: UTF8.self)
        XCTAssertFalse(text.contains("m3uUrl"))
        XCTAssertFalse(text.contains("\"type\""))
    }

    func testPlaylistDescriptionNeverContainsTheLink() throws {
        let m = try XCTUnwrap(Playlist(m3uLink: "https://ex.com/get.php?token=SECRET123"))
        XCTAssertFalse(m.description.contains("SECRET123"))
        XCTAssertFalse(m.debugDescription.contains("SECRET123"))
        XCTAssertFalse("\(m)".contains("SECRET123"))
        XCTAssertFalse(String(reflecting: m).contains("SECRET123"))
    }
}
