import XCTest
import UIKit
@testable import PeachTVPlus

/// Câblage final du module Plex (Task 16) : sélection du serveur actif, réaction au changement de
/// serveur, purge loi 25 et résolution des téléchargements `plex:`. Aucune I/O réseau/disque réelle
/// (coffre Keychain isolé par test, `UserDefaults` en suite dédiée, centre de notifications local).
@MainActor
final class PlexWiringTests: XCTestCase {

    private var store: PlexCredentialStore!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var consent: CleartextConsent!

    override func setUp() {
        super.setUp()
        store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.wiring.\(UUID().uuidString)"))
        suiteName = "test.plex.wiring.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        consent = CleartextConsent(defaults: defaults)
    }

    override func tearDown() {
        store.wipeAll()
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        consent = nil
        super.tearDown()
    }

    private func server(_ id: String, scheme: String = "https") -> PlexServer {
        PlexServer(id: id, name: "Serveur \(id)",
                   address: URL(string: "\(scheme)://\(id).example:32400")!, isLocal: false)
    }

    private func record(key: String, playlistId: String) -> DownloadRecord {
        DownloadRecord(contentKey: key, contentType: "vod", playlistId: playlistId, title: "T",
                       maskedURL: "https://x.example/f.mp4", ext: "mp4", localPath: nil,
                       status: DownloadStatus.queued.rawValue, percent: 0, bytesDownloaded: 0,
                       totalBytes: nil, resumeData: nil, errorMessage: nil, updatedAt: 0)
    }

    // MARK: - Sélection du serveur actif

    func testNoActiveServerGivesNilAccess() {
        XCTAssertNil(PlexActiveAccessFactory.make(store: store, consent: consent))
    }

    func testActiveServerGivesAccessForThatServer() {
        store.upsert(server("a"), token: "tok-a")
        store.upsert(server("b"), token: "tok-b")
        let access = PlexActiveAccessFactory.make(store: store, consent: consent)
        XCTAssertEqual(access?.server.id, "a")          // 1er serveur = actif

        store.activeServerId = "b"
        XCTAssertEqual(PlexActiveAccessFactory.make(store: store, consent: consent)?.server.id, "b")
    }

    func testEmptyTokenGivesNilAccess() {
        store.upsert(server("a"), token: "")
        XCTAssertNil(PlexActiveAccessFactory.make(store: store, consent: consent))
    }

    func testSearchAccessCarriesActiveServerAndStore() {
        store.upsert(server("a"), token: "tok-a")
        let access = PlexActiveAccessFactory.make(store: store, consent: consent)
        XCTAssertEqual(access?.searchAccess.servers.first?.server?.id, "a")
        XCTAssertTrue(access?.searchAccess.store === store)
    }

    // MARK: - Réaction au changement de serveur actif

    func testModelRefreshBumpsEpochAndRecomputesAccess() {
        let model = PlexActiveAccessModel(center: NotificationCenter()) {
            PlexActiveAccessFactory.make(store: self.store, consent: self.consent)
        }
        XCTAssertNil(model.access)
        XCTAssertEqual(model.epoch, 0)

        store.upsert(server("a"), token: "tok-a")
        model.refresh()
        XCTAssertEqual(model.access?.server.id, "a")
        XCTAssertEqual(model.epoch, 1)
    }

    func testModelReactsToActiveServerNotification() async throws {
        let center = NotificationCenter()
        let model = PlexActiveAccessModel(center: center) {
            PlexActiveAccessFactory.make(store: self.store, consent: self.consent)
        }
        store.upsert(server("a"), token: "tok-a")
        center.post(name: .plexActiveServerDidChange, object: nil)

        for _ in 0..<50 where model.epoch == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.epoch, 1)
        XCTAssertEqual(model.access?.server.id, "a")
    }

    // MARK: - Purge loi 25

    func testPlexDownloadKeysOnlySelectsPlexRecords() {
        let records = [record(key: "plex:s1:movie:1", playlistId: "plex:s1"),
                       record(key: "movie:7", playlistId: "xtream-list"),
                       record(key: "plex:s2:episode:9", playlistId: "plex:s2")]
        XCTAssertEqual(PlexDataPurge.plexDownloadKeys(in: records),
                       ["plex:s1:movie:1", "plex:s2:episode:9"])
    }

    func testWipeErasesServersTokensAndHostConsents() {
        store.upsert(server("a", scheme: "http"), token: "tok-a")
        store.upsert(server("b"), token: "tok-b")
        store.plexAccountToken = "acct"
        consent.grant(host: "a.example")
        consent.grant(host: "autre.example")           // hors Plex : doit rester

        PlexDataPurge.wipe(store: store, consent: consent)

        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.token(for: "a"))
        XCTAssertNil(store.token(for: "b"))
        XCTAssertNil(store.plexAccountToken)
        XCTAssertFalse(consent.hasConsented(host: "a.example"))
        XCTAssertTrue(consent.hasConsented(host: "autre.example"))
    }

    func testRemovingLastPlaylistPurgesPlexData() throws {
        let stores = try AppDatabase.sharedInMemory()
        let container = AppContainer(catalog: stores.catalog, downloads: stores.downloads,
                                     consent: consent, plexStore: store)
        try XCTSkipUnless(container.repository.playlists.isEmpty, "Trousseau de test non vide")

        store.upsert(server("a", scheme: "http"), token: "tok-a")
        consent.grant(host: "a.example")
        container.plexAccess.refresh()
        XCTAssertNotNil(container.plexAccess.access)
        try stores.downloads.upsert(record(key: "plex:a:movie:1", playlistId: "plex:a"))

        container.removePlaylist("inconnue")      // aucune liste restante ⇒ « tout effacer »

        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.token(for: "a"))
        XCTAssertFalse(consent.hasConsented(host: "a.example"))
        XCTAssertNil(container.plexAccess.access)
        XCTAssertNil(container.plexSearchAccess())
        XCTAssertTrue(try stores.downloads.all().isEmpty)
    }

    // MARK: - Correctifs audit sécurité (consentement, wipe, redirections)

    func testRevokeAllClearsEveryConsentButNothingElse() {
        consent.grant(host: "a.example")
        consent.grant(host: "b.example")
        defaults.set("garde", forKey: "autre.cle")
        consent.revokeAll()
        XCTAssertFalse(consent.hasConsented(host: "a.example"))
        XCTAssertFalse(consent.hasConsented(host: "b.example"))
        XCTAssertEqual(defaults.string(forKey: "autre.cle"), "garde")
    }

    func testHostIsSharedAmongRemainingServers() {
        let remaining = [server("a"), server("b")]
        XCTAssertTrue(PlexDataPurge.hostIsShared("A.example", amongRemaining: remaining))
        XCTAssertFalse(PlexDataPurge.hostIsShared("c.example", amongRemaining: remaining))
        XCTAssertFalse(PlexDataPurge.hostIsShared(nil, amongRemaining: remaining))
    }

    func testWipeRemovesClientIdentifier() {
        defaults.set("uuid", forKey: PlexClientIdentifier.storageKey)
        PlexDataPurge.wipe(store: store, consent: consent, defaults: defaults)
        XCTAssertNil(defaults.string(forKey: PlexClientIdentifier.storageKey))
    }

    func testWipeAllRemovesOrphanTokensEvenWithoutIndexBlob() throws {
        let keychain = KeychainStore(service: "test.plex.wiring.orphan.\(UUID().uuidString)")
        try keychain.set(Data("secret".utf8), account: "token.zz")      // pas de blob servers.v1
        let orphanStore = PlexCredentialStore(keychain: keychain)
        orphanStore.wipeAll()
        XCTAssertNil(try keychain.get(account: "token.zz"))
    }

    func testImageLoaderRefusesCleartextWithoutConsent() async {
        let url = URL(string: "http://a.example:32400/photo?X-Plex-Token=TKN")!
        let loader = PlexImageLoader(consent: consent)
        do {
            _ = try await loader.data(from: url)
            XCTFail("http non consenti : doit être refusé avant tout envoi")
        } catch {
            XCTAssertEqual(error as? PlexImageError, .unsupportedScheme)
        }
    }

    func testDownloadResolverRefusesCleartextWhenConsentRevoked() {
        let http = server("a", scheme: "http")
        store.upsert(http, token: "tok-a")
        let resolver = PlexDownloadResolver(
            serverLookup: { id in self.store.servers().first { $0.id == id } },
            tokenLookup: { id in self.store.token(for: id) },
            consent: consent)
        var rec = record(key: "k", playlistId: "plex:a")
        rec.maskedURL = "http://a.example:32400/library/parts/1/file.mp4"

        XCTAssertNil(resolver.resolve(rec))                  // pas de consentement
        consent.grant(host: "a.example")
        XCTAssertNotNil(resolver.resolve(rec))               // consenti
        consent.revoke(host: "a.example")
        XCTAssertNil(resolver.resolve(rec))                  // révoqué ⇒ le jeton ne part plus
    }

    func testRedirectGuardRefusesDowngradeAndHostChange() {
        let https = URL(string: "https://a.example:32400/x")!
        XCTAssertTrue(PlexRedirectGuard.allows(from: https, to: URL(string: "https://a.example:32400/y")!))
        XCTAssertFalse(PlexRedirectGuard.allows(from: https, to: URL(string: "http://a.example:32400/y")!))
        XCTAssertFalse(PlexRedirectGuard.allows(from: https, to: URL(string: "https://evil.example:32400/y")!))
        XCTAssertFalse(PlexRedirectGuard.allows(from: https, to: URL(string: "https://a.example:9999/y")!))
        XCTAssertFalse(PlexRedirectGuard.allows(from: https, to: URL(string: "ftp://a.example:32400/y")!))
    }

    func testImageMemoryCacheRemoveAll() {
        let cache = PlexImageMemoryCache()
        let url = URL(string: "https://a.example/i.png")!
        cache.store(UIImage(), for: url)
        cache.removeAll()
        XCTAssertNil(cache.image(for: url))
    }

    // MARK: - Téléchargements `plex:` (résolveur câblé)

    func testContainerRoutesPlexDownloadsThroughPlexResolver() {
        // Même composition que `AppContainer` : serveur + jeton relus au coffre, garde-fou d'hôte.
        let resolver = PlexDownloadResolver(
            serverLookup: { id in self.store.servers().first { $0.id == id } },
            tokenLookup: { id in self.store.token(for: id) })
        store.upsert(server("a"), token: "tok-a")

        let good = record(key: "k", playlistId: "plex:a")
        var goodRec = good
        goodRec.maskedURL = "https://a.example:32400/library/parts/1/file.mp4"
        let url = resolver.resolve(goodRec)
        XCTAssertEqual(url?.host, "a.example")
        XCTAssertTrue(url?.absoluteString.contains("X-Plex-Token=tok-a") == true)

        var foreign = good
        foreign.maskedURL = "https://evil.example:32400/f.mp4"     // autre hôte ⇒ jeton jamais envoyé
        XCTAssertNil(resolver.resolve(foreign))

        var unknown = good
        unknown.playlistId = "plex:inconnu"
        XCTAssertNil(resolver.resolve(unknown))
    }
}
