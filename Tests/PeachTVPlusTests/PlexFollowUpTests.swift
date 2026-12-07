import XCTest
@testable import PeachTVPlus

/// Suivis de l'audit sécurité Plex : protection de données de la base (M1), bouton « Effacer les
/// données Plex » (`purgeAllPlexData`) et recontrôle du consentement HTTP pendant la lecture.
@MainActor
final class PlexFollowUpTests: XCTestCase {

    private var store: PlexCredentialStore!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var consent: CleartextConsent!

    override func setUp() {
        super.setUp()
        store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.followup.\(UUID().uuidString)"))
        suiteName = "test.plex.followup.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        consent = CleartextConsent(defaults: defaults)
    }

    override func tearDown() {
        store.wipeAll()
        defaults.removePersistentDomain(forName: suiteName)
        store = nil; defaults = nil; consent = nil
        super.tearDown()
    }

    private func record(key: String, playlistId: String) -> DownloadRecord {
        DownloadRecord(contentKey: key, contentType: "vod", playlistId: playlistId, title: "T",
                       maskedURL: "https://x.example/f.mp4", ext: "mp4", localPath: nil,
                       status: DownloadStatus.paused.rawValue, percent: 0, bytesDownloaded: 0,
                       totalBytes: nil, resumeData: nil, errorMessage: nil, updatedAt: 0)
    }

    // MARK: - M1 : protection de données de la base

    func testCompanionPathsCoverWalShmJournal() {
        XCTAssertEqual(DatabaseFileProtection.companionPaths(of: "/x/catalogue.sqlite"),
                       ["/x/catalogue.sqlite", "/x/catalogue.sqlite-wal",
                        "/x/catalogue.sqlite-shm", "/x/catalogue.sqlite-journal"])
    }

    func testProtectionLevelIsUntilFirstUserAuthentication() {
        // PAS `.complete` : le téléchargement background doit écrire écran verrouillé.
        XCTAssertEqual(DatabaseFileProtection.level, .completeUntilFirstUserAuthentication)
    }

    func testPrepareCreatesFileAndApplyIsIdempotentAndSafe() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("protect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("catalogue.sqlite").path

        XCTAssertEqual(DatabaseFileProtection.apply(toDatabaseAt: path), 0)   // fichier absent : sans effet
        DatabaseFileProtection.prepare(path: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        DatabaseFileProtection.prepare(path: path)                           // idempotent
        DatabaseFileProtection.apply(toDatabaseAt: path)                     // ne doit jamais planter
        DatabaseFileProtection.apply(toDatabaseAt: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    // MARK: - Suivi 2 : purgeAllPlexData

    func testPurgeAllPlexDataErasesPlexAndKeepsXtream() async throws {
        let stores = try AppDatabase.sharedInMemory()
        let container = AppContainer(catalog: stores.catalog, downloads: stores.downloads,
                                     consent: consent, plexStore: store)
        let plexServer = PlexServer(id: "a", name: "A",
                                    address: URL(string: "http://a.example:32400")!, isLocal: false)
        store.upsert(plexServer, token: "tok-a")
        store.plexAccountToken = "acct"
        consent.grant(host: "a.example")            // hôte Plex : révoqué
        consent.grant(host: "xtream.example")       // hôte Xtream : conservé
        container.plexAccess.refresh()
        XCTAssertNotNil(container.plexAccess.access)
        try stores.downloads.upsert(record(key: "plex:a:movie:1", playlistId: "plex:a"))
        try stores.downloads.upsert(record(key: "movie:7", playlistId: "xtream-list"))

        container.purgeAllPlexData()

        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertNil(store.token(for: "a"))
        XCTAssertNil(store.plexAccountToken)
        XCTAssertFalse(consent.hasConsented(host: "a.example"))
        XCTAssertTrue(consent.hasConsented(host: "xtream.example"))
        XCTAssertNil(container.plexAccess.access)
        XCTAssertNil(container.plexSearchAccess())

        // La suppression des lignes passe par la file du DownloadManager (asynchrone).
        var attempts = 0
        while try stores.downloads.all().count > 1, attempts < 100 {
            try await Task.sleep(for: .milliseconds(20))
            attempts += 1
        }
        let remaining = try stores.downloads.all().map(\.contentKey)
        XCTAssertEqual(remaining, ["movie:7"])
    }

    // MARK: - Suivi 3 : recontrôle du consentement HTTP

    private let plexHTTP = URL(string: "http://a.example:32400/library/parts/1/file.mp4?download=1&X-Plex-Token=TKN")!

    func testGuardAppliesOnlyToHTTPPlexTokenURLs() {
        XCTAssertTrue(PlaybackConsentGuard.carriesPlexToken(plexHTTP))
        XCTAssertFalse(PlaybackConsentGuard.carriesPlexToken(
            URL(string: "https://a.example/f.mp4?X-Plex-Token=TKN")!))       // https
        XCTAssertFalse(PlaybackConsentGuard.carriesPlexToken(
            URL(string: "http://s/movie/u/p/1.mp4")!))                        // Xtream
        XCTAssertFalse(PlaybackConsentGuard.carriesPlexToken(URL(fileURLWithPath: "/tmp/f.mp4")))
    }

    func testBlockingErrorFollowsConsent() {
        XCTAssertNil(PlaybackConsentGuard.blockingError(for: plexHTTP, consent: nil))
        XCTAssertEqual(PlaybackConsentGuard.blockingError(for: plexHTTP, consent: consent), .cleartextRevoked)
        consent.grant(host: "a.example")
        XCTAssertNil(PlaybackConsentGuard.blockingError(for: plexHTTP, consent: consent))
    }

    func testCastPlanURLIsGuardedByConsent() {
        let plex = CastMediaPlan.make(for: PlaybackRequest(url: plexHTTP, title: "T", isLive: false))
        XCTAssertEqual(PlaybackConsentGuard.blockingError(for: plex.url, consent: consent), .cleartextRevoked)
        XCTAssertNil(PlaybackConsentGuard.blockingError(for: plex.url, consent: nil))   // fail-open (tests)
        consent.grant(host: "a.example")
        XCTAssertNil(PlaybackConsentGuard.blockingError(for: plex.url, consent: consent))

        let xtream = CastMediaPlan.make(for: PlaybackRequest(
            url: URL(string: "http://s/live/u/p/1.ts")!, title: "T", isLive: true))
        XCTAssertNil(PlaybackConsentGuard.blockingError(for: xtream.url,
                                                        consent: CleartextConsent(defaults: defaults)))
    }

    func testCoordinatorRefusesPlexHTTPWithoutConsent() {
        let factory = PlaybackCoordinatorTests.FakeFactory()
        let sut = PlaybackCoordinator(factory: factory)
        sut.consent = consent
        sut.play(url: plexHTTP, isLive: false)
        XCTAssertEqual(sut.state, .failed(.cleartextRevoked))
        XCTAssertTrue(factory.created.isEmpty)               // aucun moteur : le jeton ne part pas
    }

    func testCoordinatorStopsEngineWhenConsentRevokedDuringPlayback() {
        let factory = PlaybackCoordinatorTests.FakeFactory()
        let sut = PlaybackCoordinator(factory: factory)
        sut.consent = consent
        consent.grant(host: "a.example")
        sut.play(url: plexHTTP, isLive: false)
        XCTAssertEqual(factory.created.count, 1)

        sut.recheckConsent()                                  // toujours consenti : rien
        XCTAssertEqual(factory.last.stopCalled, 0)

        consent.revoke(host: "a.example")
        sut.recheckConsent()
        XCTAssertEqual(sut.state, .failed(.cleartextRevoked))
        XCTAssertEqual(factory.last.stopCalled, 1)
    }

    func testCoordinatorLeavesXtreamAndHTTPSUntouched() {
        let factory = PlaybackCoordinatorTests.FakeFactory()
        let sut = PlaybackCoordinator(factory: factory)
        sut.consent = consent                                 // aucun consentement accordé
        sut.play(url: URL(string: "http://s/movie/u/p/1.mp4")!, isLive: false)
        sut.recheckConsent()
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(factory.last.stopCalled, 0)

        sut.play(url: URL(string: "https://a.example/f.mp4?X-Plex-Token=TKN")!, isLive: false)
        sut.recheckConsent()
        XCTAssertEqual(factory.created.count, 2)
        XCTAssertNotEqual(sut.state, .failed(.cleartextRevoked))
    }
}
