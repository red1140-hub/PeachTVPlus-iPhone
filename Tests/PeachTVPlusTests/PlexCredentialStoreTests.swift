import XCTest
@testable import PeachTVPlus

/// Store Keychain des serveurs Plex. Service **unique par test** (isolation) ; nettoyage en
/// `tearDown`. (Le Keychain fonctionne sur simulateur iOS en CI.)
final class PlexCredentialStoreTests: XCTestCase {

    private var store: PlexCredentialStore!
    private var keychain: KeychainStore!

    override func setUp() {
        super.setUp()
        keychain = KeychainStore(service: "test.plex.\(UUID().uuidString)")
        store = PlexCredentialStore(keychain: keychain)
    }

    override func tearDown() {
        store.wipeAll()
        store = nil
        keychain = nil
        super.tearDown()
    }

    private func server(_ id: String, host: String = "h.example") -> PlexServer {
        PlexServer(id: id, name: "Serveur \(id)", address: URL(string: "https://\(host):32400")!, isLocal: false)
    }

    func testEmptyWhenNothingStored() {
        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.activeServerId)
        XCTAssertNil(store.plexAccountToken)
        XCTAssertNil(store.token(for: "inconnu"))
    }

    func testUpsertAndReadServerRoundTrip() {
        let s = server("a")
        store.upsert(s, token: "TKN")
        XCTAssertEqual(store.servers(), [s])
        XCTAssertEqual(store.token(for: "a"), "TKN")
    }

    func testUpsertSameIdReplacesInsteadOfDuplicating() {
        store.upsert(server("a", host: "old.example"), token: "OLD")
        store.upsert(server("a", host: "new.example"), token: "NEW")
        XCTAssertEqual(store.servers().count, 1)
        XCTAssertEqual(store.servers().first?.address.host, "new.example")
        XCTAssertEqual(store.token(for: "a"), "NEW")
    }

    func testTokenIsNotStoredInServersBlob() throws {
        store.upsert(server("a"), token: "SECRET-TOKEN")
        let blob = try XCTUnwrap(try keychain.get(account: "servers.v1"))
        XCTAssertFalse(String(decoding: blob, as: UTF8.self).contains("SECRET-TOKEN"))
    }

    func testRemoveServerDropsTokenToo() {
        store.upsert(server("a"), token: "TKN")
        store.remove(serverId: "a")
        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.token(for: "a"))
    }

    func testFirstServerBecomesActiveAndRemovalFallsBack() {
        store.upsert(server("a"), token: "1")
        store.upsert(server("b"), token: "2")
        XCTAssertEqual(store.activeServerId, "a")
        store.activeServerId = "b"
        store.remove(serverId: "b")
        XCTAssertEqual(store.activeServerId, "a")     // repli sur le premier restant
        store.remove(serverId: "a")
        XCTAssertNil(store.activeServerId)
    }

    func testActiveServerPersists() {
        store.upsert(server("a"), token: "1")
        store.upsert(server("b"), token: "2")
        store.activeServerId = "b"
        // Nouvelle instance sur le même Keychain = relecture à froid.
        let reopened = PlexCredentialStore(keychain: keychain)
        XCTAssertEqual(reopened.activeServerId, "b")
        XCTAssertEqual(reopened.servers().map(\.id), ["a", "b"])
    }

    func testStaleActiveIdFallsBackToFirst() {
        store.upsert(server("a"), token: "1")
        store.activeServerId = "id-fantome"
        XCTAssertEqual(store.activeServerId, "a")
    }

    func testPlexAccountTokenRoundTripAndClear() {
        store.plexAccountToken = "ACCT"
        XCTAssertEqual(store.plexAccountToken, "ACCT")
        store.plexAccountToken = nil
        XCTAssertNil(store.plexAccountToken)
    }

    func testCorruptedBlobResetsWithoutCrash() throws {
        try keychain.set(Data("pas du json".utf8), account: "servers.v1")
        XCTAssertTrue(store.servers().isEmpty)
        store.upsert(server("a"), token: "T")        // le store reste utilisable après réinitialisation
        XCTAssertEqual(store.servers().count, 1)
    }

    func testWipeAllClearsServersTokensAndAccount() { // loi 25
        store.upsert(server("a"), token: "1")
        store.upsert(server("b"), token: "2")
        store.plexAccountToken = "ACCT"
        store.wipeAll()
        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.token(for: "a"))
        XCTAssertNil(store.token(for: "b"))
        XCTAssertNil(store.plexAccountToken)
        XCTAssertNil(store.activeServerId)
    }
}
