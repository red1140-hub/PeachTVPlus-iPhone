import XCTest
@testable import PeachTVPlus

/// `PlexConnectViewModel` : vrai `PlexCredentialStore` (Keychain isolé par test), consentement HTTP
/// sur un `UserDefaults` jetable, backend factice.
@MainActor
final class PlexConnectViewModelTests: XCTestCase {

    private final class FakeBackend: PlexConnectBackend, @unchecked Sendable {
        var testResult: Result<Void, Error> = .success(())
        var discoverResult: Result<[PlexDiscoveredServer], Error> = .success([])
        private(set) var testedServers: [PlexServer] = []
        private(set) var testedTokens: [String] = []

        func testConnection(server: PlexServer, token: String) async throws {
            testedServers.append(server)
            testedTokens.append(token)
            try testResult.get()
        }
        func discover(accountToken: String) async throws -> [PlexDiscoveredServer] {
            try discoverResult.get()
        }
    }

    private var store: PlexCredentialStore!
    private var backend: FakeBackend!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.connect.\(UUID().uuidString)"))
        backend = FakeBackend()
        suite = "test.plex.consent.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        store.wipeAll()
        defaults.removePersistentDomain(forName: suite)
        store = nil; backend = nil; defaults = nil; suite = nil
        super.tearDown()
    }

    private func makeVM(reconnecting: PlexServer? = nil) -> PlexConnectViewModel {
        PlexConnectViewModel(store: store, backend: backend,
                             consent: CleartextConsent(defaults: defaults),
                             reconnecting: reconnecting, center: NotificationCenter())
    }

    // MARK: - Validation

    func testParseAddressRejectsNonHttpSchemesAndEmptyHost() {
        XCTAssertNil(PlexConnectViewModel.parseAddress("ftp://host:32400"))
        XCTAssertNil(PlexConnectViewModel.parseAddress("file:///etc/passwd"))
        XCTAssertNil(PlexConnectViewModel.parseAddress("javascript:alert(1)"))
        XCTAssertNil(PlexConnectViewModel.parseAddress("http://"))
        XCTAssertNil(PlexConnectViewModel.parseAddress("192.168.1.10:32400"))
        XCTAssertNil(PlexConnectViewModel.parseAddress("   "))
        XCTAssertNil(PlexConnectViewModel.parseAddress("http://user:pass@host:32400"))
    }

    func testParseAddressNormalizesToBaseURL() {
        XCTAssertEqual(PlexConnectViewModel.parseAddress(" HTTPS://plex.example:32400/web/index.html?x=1#f ")?.absoluteString,
                       "https://plex.example:32400")
    }

    func testInvalidURLRejectedWithoutBackendCall() async {
        let vm = makeVM()
        vm.address = "ftp://192.168.1.10:32400"
        vm.token = "tok"
        let ok = await vm.addManualServer()
        XCTAssertFalse(ok)
        XCTAssertNotNil(vm.error)
        XCTAssertTrue(backend.testedServers.isEmpty)
        XCTAssertTrue(store.servers().isEmpty)
    }

    func testEmptyTokenRejected() async {
        let vm = makeVM()
        vm.address = "https://plex.example:32400"
        vm.token = "   "
        let ok = await vm.addManualServer()
        XCTAssertFalse(ok)
        XCTAssertNotNil(vm.error)
        XCTAssertTrue(backend.testedServers.isEmpty)
    }

    func testIsLocalHost() {
        XCTAssertTrue(PlexConnectViewModel.isLocalHost("192.168.1.10"))
        XCTAssertTrue(PlexConnectViewModel.isLocalHost("10.0.0.5"))
        XCTAssertTrue(PlexConnectViewModel.isLocalHost("172.20.1.1"))
        XCTAssertTrue(PlexConnectViewModel.isLocalHost("nas.local"))
        XCTAssertFalse(PlexConnectViewModel.isLocalHost("172.40.1.1"))
        XCTAssertFalse(PlexConnectViewModel.isLocalHost("plex.example"))
    }

    // MARK: - Enregistrement manuel

    func testAddManualServerPersistsToStoreWithToken() async {
        let vm = makeVM()
        vm.name = "Salon"
        vm.address = "https://plex.example:32400/"
        vm.token = "secret-token"
        let ok = await vm.addManualServer()
        XCTAssertTrue(ok)
        XCTAssertNil(vm.error)
        let saved = store.servers()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].name, "Salon")
        XCTAssertEqual(saved[0].address.absoluteString, "https://plex.example:32400")
        XCTAssertFalse(saved[0].isLocal)
        XCTAssertEqual(store.token(for: saved[0].id), "secret-token")
        XCTAssertEqual(store.activeServerId, saved[0].id)        // 1er serveur = actif
        XCTAssertEqual(backend.testedTokens, ["secret-token"])
        XCTAssertEqual(vm.token, "")                             // secret purgé de la vue
        XCTAssertTrue(vm.didSave)
    }

    func testNameDefaultsToHostAndLocalFlagDetected() async {
        let vm = makeVM()
        vm.address = "https://192.168.1.10:32400"
        vm.token = "t"
        _ = await vm.addManualServer()
        XCTAssertEqual(store.servers().first?.name, "192.168.1.10")
        XCTAssertEqual(store.servers().first?.isLocal, true)
    }

    func testTokenRejectedShowsDistinctMessageAndDoesNotSave() async {
        backend.testResult = .failure(PlexError.tokenExpired)
        let vm = makeVM()
        vm.address = "https://plex.example:32400"
        vm.token = "bad"
        let ok = await vm.addManualServer()
        XCTAssertFalse(ok)
        XCTAssertEqual(vm.error, String(localized: "Jeton refusé par le serveur. Vérifie le jeton X-Plex."))
        XCTAssertTrue(store.servers().isEmpty)
    }

    func testTransportFailureMessageDiffersFromTokenRefused() async {
        backend.testResult = .failure(PlexError.transport("délai dépassé"))
        let vm = makeVM()
        vm.address = "https://plex.example:32400"
        vm.token = "t"
        let ok = await vm.addManualServer()
        XCTAssertFalse(ok)
        XCTAssertNotEqual(vm.error, String(localized: "Jeton refusé par le serveur. Vérifie le jeton X-Plex."))
        XCTAssertEqual(vm.error, PlexError.transport("délai dépassé").frenchMessage)
        XCTAssertTrue(store.servers().isEmpty)
    }

    // MARK: - Consentement HTTP

    func testCleartextHostRequiresConsent() async {
        let vm = makeVM()
        vm.address = "http://192.168.1.10:32400"
        vm.token = "t"
        let ok = await vm.addManualServer()
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.needsCleartextConsent)
        XCTAssertTrue(backend.testedServers.isEmpty)             // rien n'est envoyé en clair
        XCTAssertTrue(store.servers().isEmpty)
    }

    func testConfirmCleartextGrantsConsentAndSaves() async {
        let vm = makeVM()
        vm.address = "http://192.168.1.10:32400"
        vm.token = "t"
        _ = await vm.addManualServer()
        let ok = await vm.confirmCleartextAndSave()
        XCTAssertTrue(ok)
        XCTAssertFalse(vm.needsCleartextConsent)
        XCTAssertTrue(CleartextConsent(defaults: defaults).hasConsented(host: "192.168.1.10"))
        XCTAssertEqual(store.servers().count, 1)
    }

    func testPreviouslyConsentedHostSavesWithoutPrompt() async {
        CleartextConsent(defaults: defaults).grant(host: "192.168.1.10")
        let vm = makeVM()
        vm.address = "http://192.168.1.10:32400"
        vm.token = "t"
        let ok = await vm.addManualServer()
        XCTAssertTrue(ok)
        XCTAssertFalse(vm.needsCleartextConsent)
    }

    // MARK: - Reconnexion

    func testReconnectingPrefillsAndReplacesTokenOfSameServer() async {
        let old = PlexServer(id: "srv-1", name: "Salon",
                             address: URL(string: "https://plex.example:32400")!, isLocal: false)
        store.upsert(old, token: "old-token")
        let vm = makeVM(reconnecting: old)
        XCTAssertEqual(vm.address, "https://plex.example:32400")
        XCTAssertEqual(vm.name, "Salon")
        XCTAssertEqual(vm.token, "")                             // jamais pré-rempli

        vm.token = "new-token"
        let ok = await vm.addManualServer()
        XCTAssertTrue(ok)
        XCTAssertEqual(store.servers().count, 1)                 // pas de doublon
        XCTAssertEqual(store.servers().first?.id, "srv-1")
        XCTAssertEqual(store.token(for: "srv-1"), "new-token")
    }

    // MARK: - Découverte plex.tv

    private func resources(_ json: String) throws -> ResourcesDTO {
        try JSONDecoder().decode(ResourcesDTO.self, from: Data(json.utf8))
    }

    func testDiscoverViaPlexAccountReturnsServersAndStoresAccountToken() async {
        let srv = PlexServer(id: "m1", name: "Maison",
                             address: URL(string: "https://192-168-1-10.abc.plex.direct:32400")!, isLocal: true)
        backend.discoverResult = .success([PlexDiscoveredServer(server: srv, accessToken: "access-1")])
        let vm = makeVM()
        vm.rememberAccountToken = true
        vm.accountToken = "account-tok"
        let found = await vm.discoverViaPlexAccount()
        XCTAssertEqual(found.map(\.server), [srv])
        XCTAssertEqual(vm.discovered.count, 1)
        XCTAssertEqual(store.plexAccountToken, "account-tok")
        XCTAssertEqual(vm.accountToken, "")
    }

    func testAccountTokenNotPersistedByDefault() async {
        let srv = PlexServer(id: "m1", name: "Maison",
                             address: URL(string: "https://a.plex.direct:32400")!, isLocal: true)
        backend.discoverResult = .success([PlexDiscoveredServer(server: srv, accessToken: "access-1")])
        let vm = makeVM()
        XCTAssertFalse(vm.rememberAccountToken)
        vm.accountToken = "account-tok"
        let found = await vm.discoverViaPlexAccount()
        XCTAssertEqual(found.count, 1)                           // la découverte marche sans persistance
        XCTAssertNil(store.plexAccountToken)
        XCTAssertEqual(vm.accountToken, "")
    }

    func testStoredAccountDiscoveryClearsFieldEvenOnFailure() async {
        store.plexAccountToken = "stored"
        backend.discoverResult = .failure(PlexError.transport("x"))
        let vm = makeVM()
        _ = await vm.discoverWithStoredAccount()
        XCTAssertEqual(vm.accountToken, "")
    }

    func testCancelCleartextClearsSecrets() async {
        let vm = makeVM()
        vm.address = "http://192.168.1.10:32400"
        vm.token = "t"
        vm.accountToken = "a"
        _ = await vm.addManualServer()
        vm.cancelCleartext()
        XCTAssertFalse(vm.needsCleartextConsent)
        XCTAssertEqual(vm.token, "")
        XCTAssertEqual(vm.accountToken, "")
    }

    func testFailedCleartextTestRevokesConsent() async {
        backend.testResult = .failure(PlexError.tokenExpired)
        let vm = makeVM()
        vm.address = "http://192.168.1.10:32400"
        vm.token = "t"
        _ = await vm.addManualServer()
        let ok = await vm.confirmCleartextAndSave()
        XCTAssertFalse(ok)
        XCTAssertFalse(CleartextConsent(defaults: defaults).hasConsented(host: "192.168.1.10"))
    }

    // MARK: - Invariant id / adresse

    func testDiscoveredSelectionWinsOverReconnectingId() async {
        let old = PlexServer(id: "srv-1", name: "Salon",
                             address: URL(string: "https://plex.example:32400")!, isLocal: false)
        store.upsert(old, token: "old-token")
        let other = PlexServer(id: "m9", name: "Autre",
                               address: URL(string: "https://other.plex.direct:32400")!, isLocal: false)
        let vm = makeVM(reconnecting: old)
        let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: other, accessToken: "acc-9"))
        XCTAssertTrue(ok)
        XCTAssertEqual(store.token(for: "srv-1"), "old-token")   // l'ancien serveur n'est pas écrasé
        XCTAssertEqual(store.token(for: "m9"), "acc-9")
    }

    func testManualAddressEditDropsDiscoveredId() async {
        backend.testResult = .failure(PlexError.transport("x"))
        let other = PlexServer(id: "m9", name: "Autre",
                               address: URL(string: "https://other.plex.direct:32400")!, isLocal: false)
        let vm = makeVM()
        _ = await vm.selectDiscovered(PlexDiscoveredServer(server: other, accessToken: "acc-9"))
        // Échec : l'id découvert est périmé ; l'utilisateur saisit une autre adresse puis réussit.
        backend.testResult = .success(())
        vm.address = "https://manual.example:32400"
        vm.token = "manual-token"
        let ok = await vm.addManualServer()
        XCTAssertTrue(ok)
        XCTAssertNil(store.token(for: "m9"))
        XCTAssertEqual(store.servers().first?.address.absoluteString, "https://manual.example:32400")
    }

    func testEditingAddressWhileConsentPendingDropsDiscoveredId() async {
        let other = PlexServer(id: "m9", name: "Autre",
                               address: URL(string: "http://10.0.0.9:32400")!, isLocal: true)
        let vm = makeVM()
        let first = await vm.selectDiscovered(PlexDiscoveredServer(server: other, accessToken: "acc-9"))
        XCTAssertFalse(first)
        XCTAssertTrue(vm.needsCleartextConsent)                  // en attente : l'id reste mémorisé
        vm.address = "https://manual.example:32400"              // édition manuelle
        let ok = await vm.addManualServer()
        XCTAssertTrue(ok)
        XCTAssertNil(store.token(for: "m9"))
        XCTAssertNotEqual(store.servers().first?.id, "m9")
    }

    func testFailedSaveResetsForcedIdSoRetryDoesNotReuseIt() async {
        backend.testResult = .failure(PlexError.tokenExpired)
        let other = PlexServer(id: "m9", name: "Autre",
                               address: URL(string: "https://other.plex.direct:32400")!, isLocal: false)
        let vm = makeVM()
        _ = await vm.selectDiscovered(PlexDiscoveredServer(server: other, accessToken: "acc-9"))
        backend.testResult = .success(())
        vm.token = "acc-9"                                       // même adresse, nouvelle tentative
        _ = await vm.addManualServer()
        XCTAssertNotEqual(store.servers().first?.id, "m9")       // id périmé non réutilisé
        XCTAssertEqual(store.servers().count, 1)
    }

    func testSelectDiscoveredSavesWithServerAccessToken() async {
        let srv = PlexServer(id: "m1", name: "Maison",
                             address: URL(string: "https://192-168-1-10.abc.plex.direct:32400")!, isLocal: true)
        let vm = makeVM()
        let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: srv, accessToken: "access-1"))
        XCTAssertTrue(ok)
        XCTAssertEqual(store.servers().first?.id, "m1")
        XCTAssertEqual(store.token(for: "m1"), "access-1")
    }

    func testDiscoverRejectedAccountTokenSetsMessage() async {
        backend.discoverResult = .failure(PlexError.tokenExpired)
        let vm = makeVM()
        vm.accountToken = "bad"
        let found = await vm.discoverViaPlexAccount()
        XCTAssertTrue(found.isEmpty)
        XCTAssertNotNil(vm.discoveryMessage)
        XCTAssertNil(store.plexAccountToken)
    }

    func testPlexTVMappingIgnoresServersWithoutOwnAccessToken() throws {
        let dto = try resources("""
        [
          {"name":"Maison","clientIdentifier":"m1","provides":"server","accessToken":"acc-1",
           "connections":[{"uri":"https://a.plex.direct:32400","local":true,"relay":false}]},
          {"name":"Téléphone","clientIdentifier":"p1","provides":"client","connections":[]},
          {"name":"Ami","clientIdentifier":"m2","provides":"server",
           "connections":[{"uri":"https://b.plex.direct:32400","local":false,"relay":false}]}
        ]
        """)
        let found = PlexTVAPI.discovered(dto)
        XCTAssertEqual(found.map(\.server.id), ["m1"])           // m2 sans accessToken propre : écarté
        XCTAssertEqual(found[0].accessToken, "acc-1")
        XCTAssertEqual(found[0].server.isLocal, true)
    }
}
