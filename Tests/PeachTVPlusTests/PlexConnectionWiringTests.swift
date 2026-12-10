import XCTest
@testable import PeachTVPlus

/// Lot D4b — câblage runtime des connexions Plex : `PlexConnectionSettler`, `PlexActiveAccessModel`
/// (résolution asynchrone + `epoch++`), écran de connexion (résoudre avant d'enregistrer), écran Serveurs
/// (direct / relais / hors ligne) et purge multi-connexions. Aucun réseau : faux résolveurs injectés.
@MainActor
final class PlexConnectionWiringTests: XCTestCase {

    // MARK: - Doublures

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class TestClock {
        var date = Date(timeIntervalSince1970: 1_000_000)
    }

    private final class PostCounter: @unchecked Sendable {
        private(set) var count = 0
        private var observer: NSObjectProtocol?
        private let center: NotificationCenter
        init(_ center: NotificationCenter) {
            self.center = center
            observer = center.addObserver(forName: .plexActiveServerDidChange, object: nil, queue: nil) { [weak self] _ in
                self?.count += 1
            }
        }
        deinit { if let observer { center.removeObserver(observer) } }
    }

    private final class ConnectBackend: PlexConnectBackend, @unchecked Sendable {
        private(set) var tested: [PlexServer] = []
        func testConnection(server: PlexServer, token: String) async throws { tested.append(server) }
        func discover(accountToken: String) async throws -> [PlexDiscoveredServer] { [] }
    }

    private final class ServerBackend: PlexServerBackend, @unchecked Sendable {
        var ping: [String: Bool] = [:]
        func libraries(for server: PlexServer, token: String) async throws -> [PlexLibrary] { [] }
        func ping(server: PlexServer, token: String) async -> Bool { ping[server.id] ?? true }
    }

    private let direct = PlexConnection(url: URL(string: "https://d.example:32400")!, isLocal: false, isRelay: false)
    private let lan = PlexConnection(url: URL(string: "http://192.168.1.10:32400")!, isLocal: true, isRelay: false)
    private let relay = PlexConnection(url: URL(string: "https://r.example:443")!, isLocal: false, isRelay: true)

    private var store: PlexCredentialStore!
    private var consent: CleartextConsent!
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.d4b.\(UUID().uuidString)"))
        suite = "test.plex.d4b.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        consent = CleartextConsent(defaults: defaults)
    }

    override func tearDown() {
        store.wipeAll()
        defaults.removePersistentDomain(forName: suite)
        store = nil; consent = nil; defaults = nil; suite = nil
        super.tearDown()
    }

    /// Serveur « découvert » : adresse courante = directe, trois connexions.
    private func discoveredServer(_ id: String = "m1") -> PlexServer {
        PlexServer(id: id, name: "Salon", address: direct.url, isLocal: false, connections: [lan, direct, relay])
    }

    private func manualServer(_ id: String = "man") -> PlexServer {
        PlexServer(id: id, name: "Manuel", address: URL(string: "https://man.example:32400")!, isLocal: false)
    }

    private func settler(counter: Counter = Counter(),
                         _ resolution: PlexConnectionResolution) -> PlexConnectionSettler {
        PlexConnectionSettler(store: store, resolve: { _, _ in counter.bump(); return resolution })
    }

    private func makeModel(_ settler: PlexConnectionSettler?, clock: TestClock = TestClock()) -> PlexActiveAccessModel {
        PlexActiveAccessModel(center: NotificationCenter(), settler: settler, now: { clock.date }) {
            PlexActiveAccessFactory.make(store: self.store, consent: self.consent)
        }
    }

    // MARK: - Settler

    func testSettlerRefusesForeignHostAndPersistsNothing() async {
        store.upsert(discoveredServer(), token: "t")
        let evil = PlexConnection(url: URL(string: "https://evil.example:32400")!, isLocal: false, isRelay: false)
        let result = await settler(.resolved(evil)).settle(server: discoveredServer(), token: "t")
        XCTAssertNil(result)
        XCTAssertEqual(store.servers().first?.address, direct.url)
    }

    func testIssueMappingCoversEveryNonResolvedCase() {
        XCTAssertNil(PlexConnectionIssue(.resolved(direct)))
        XCTAssertEqual(PlexConnectionIssue(.unauthorized), .tokenInvalid)
        XCTAssertEqual(PlexConnectionIssue(.accessDenied(403)), .accessDenied(403))
        XCTAssertEqual(PlexConnectionIssue(.localOnly), .localOnly)
        XCTAssertEqual(PlexConnectionIssue(.consentMissing), .consentMissing)
        XCTAssertEqual(PlexConnectionIssue(.identityMismatch), .identityMismatch)
        XCTAssertEqual(PlexConnectionIssue(.unreachable), .unreachable)
    }

    func testIssueActions() {
        XCTAssertTrue(PlexConnectionIssue.tokenInvalid.offersTokenFix)
        XCTAssertFalse(PlexConnectionIssue.accessDenied(403).offersTokenFix)     // pas de « Corriger » (D1)
        XCTAssertTrue(PlexConnectionIssue.accessDenied(403).offersRetry)
        XCTAssertTrue(PlexConnectionIssue.identityMismatch.offersReconnect)
        XCTAssertTrue(PlexConnectionIssue.localOnly.message.contains("réseau local"))
    }

    // MARK: - PlexActiveAccessModel

    func testResolveActiveSwitchesToRelayAndBumpsEpoch() async {
        store.upsert(discoveredServer(), token: "t")
        let model = makeModel(settler(.resolved(relay)))
        XCTAssertEqual(model.epoch, 0)

        await model.resolveActive()

        XCTAssertEqual(model.epoch, 1)
        XCTAssertEqual(model.link, .relay)
        XCTAssertEqual(model.access?.server.address, relay.url)
        XCTAssertEqual(store.servers().first?.address, relay.url)      // persisté via updateAddress
    }

    func testResolveActiveSameAddressKeepsEpoch() async {
        store.upsert(discoveredServer(), token: "t")
        let model = makeModel(settler(.resolved(direct)))
        await model.resolveActive()
        XCTAssertEqual(model.epoch, 0)
        XCTAssertEqual(model.link, .direct)
    }

    func testEveryFailureIsRenderedAndKeepsAddress() async {
        let cases: [(PlexConnectionResolution, PlexConnectionIssue)] = [
            (.unauthorized, .tokenInvalid), (.accessDenied(402), .accessDenied(402)), (.localOnly, .localOnly),
            (.consentMissing, .consentMissing), (.identityMismatch, .identityMismatch), (.unreachable, .unreachable)
        ]
        for (resolution, issue) in cases {
            store.upsert(discoveredServer(), token: "t")
            let model = makeModel(settler(resolution))
            await model.resolveActive()
            XCTAssertEqual(model.link, .issue(issue))
            XCTAssertEqual(model.epoch, 0)
            XCTAssertEqual(model.access?.server.address, direct.url)
        }
    }

    func testManualServerIsNeverProbed() async {
        store.upsert(manualServer(), token: "t")
        let counter = Counter()
        let model = makeModel(settler(counter: counter, .resolved(relay)))
        await model.resolveActive(force: true)
        await model.resolveAfterTransportFailure()
        XCTAssertEqual(counter.count, 0)
        XCTAssertEqual(model.link, .unknown)
    }

    func testNoSettlerMeansNoResolution() async {
        store.upsert(discoveredServer(), token: "t")
        let model = makeModel(nil)
        await model.resolveActive(force: true)
        XCTAssertEqual(model.link, .unknown)
        XCTAssertEqual(model.epoch, 0)
    }

    func testFreshnessSkipsRepeatedResolutionButForceDoesNot() async {
        store.upsert(discoveredServer(), token: "t")
        let counter = Counter()
        let model = makeModel(settler(counter: counter, .resolved(direct)))
        await model.resolveActive()
        await model.resolveActive()                 // < 60 s : ignoré
        XCTAssertEqual(counter.count, 1)
        await model.resolveActive(force: true)
        XCTAssertEqual(counter.count, 2)
    }

    func testTransportFallbackRunsOnlyOncePerWindow() async {
        store.upsert(discoveredServer(), token: "t")
        let counter = Counter()
        let clock = TestClock()
        let model = makeModel(settler(counter: counter, .resolved(direct)), clock: clock)
        await model.resolveAfterTransportFailure()
        await model.resolveAfterTransportFailure()  // même fenêtre : pas de boucle
        XCTAssertEqual(counter.count, 1)
        clock.date.addTimeInterval(PlexActiveAccessModel.fallbackCooldown + 1)
        await model.resolveAfterTransportFailure()
        XCTAssertEqual(counter.count, 2)
    }

    func testRefreshLaunchesAsyncResolution() async throws {
        store.upsert(discoveredServer(), token: "t")
        let counter = Counter()
        let model = makeModel(settler(counter: counter, .resolved(relay)))
        model.refresh()
        for _ in 0..<100 where model.epoch < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(model.epoch, 2)              // 1 = refresh, 2 = adresse changée (relais)
        XCTAssertEqual(model.access?.server.address, relay.url)
    }

    // MARK: - Purge multi-connexions

    func testHostIsSharedConsidersEveryConnectionHost() {
        let remaining = [discoveredServer()]
        XCTAssertTrue(PlexDataPurge.hostIsShared("192.168.1.10", amongRemaining: remaining))   // connexion http
        XCTAssertTrue(PlexDataPurge.hostIsShared("R.example", amongRemaining: remaining))      // relais
        XCTAssertFalse(PlexDataPurge.hostIsShared("autre.example", amongRemaining: remaining))
    }

    func testConsentHostsIncludeConnectionsWithoutDuplicates() {
        let hosts = PlexDataPurge.consentHosts(for: [discoveredServer("a"), discoveredServer("b")])
        XCTAssertEqual(Set(hosts.map { $0.lowercased() }), ["192.168.1.10", "d.example", "r.example"])
        XCTAssertEqual(hosts.count, 3)
    }

    func testWipeRevokesConsentOfHttpConnectionHost() {
        store.upsert(discoveredServer(), token: "t")
        consent.grant(host: "192.168.1.10")
        PlexDataPurge.wipe(store: store, consent: consent, defaults: defaults)
        XCTAssertFalse(consent.hasConsented(host: "192.168.1.10"))
    }

    // MARK: - Écran de connexion

    private func makeConnectVM(_ resolution: PlexConnectionResolution?,
                               backend: ConnectBackend) -> PlexConnectViewModel {
        var resolve: PlexResolveFunction?
        if let resolution { resolve = { _, _ in resolution } }
        return PlexConnectViewModel(store: store, backend: backend, consent: consent,
                                    center: NotificationCenter(), resolve: resolve)
    }

    func testSelectDiscoveredSavesWinningConnectionAsAddress() async {
        let backend = ConnectBackend()
        let vm = makeConnectVM(.resolved(relay), backend: backend)
        let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: discoveredServer(), accessToken: "acc"))
        XCTAssertTrue(ok)
        let saved = store.servers().first
        XCTAssertEqual(saved?.address, relay.url)
        XCTAssertEqual(saved?.isLocal, false)
        XCTAssertEqual(saved?.connections.count, 3)                  // toutes les connexions conservées
        XCTAssertEqual(store.token(for: "m1"), "acc")
        XCTAssertEqual(backend.tested.first?.address, relay.url)
    }

    func testSelectDiscoveredFailuresShowFrenchMessageAndSaveNothing() async {
        let cases: [(PlexConnectionResolution, String)] = [
            (.localOnly, PlexConnectionIssue.localOnly.message),
            (.unauthorized, String(localized: "Jeton refusé par le serveur. Vérifie le jeton X-Plex.")),
            (.accessDenied(403), PlexConnectionIssue.accessDenied(403).message),
            (.identityMismatch, PlexConnectionIssue.identityMismatch.message),
            (.unreachable, PlexConnectionIssue.unreachable.message)
        ]
        for (resolution, message) in cases {
            let backend = ConnectBackend()
            let vm = makeConnectVM(resolution, backend: backend)
            let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: discoveredServer(), accessToken: "acc"))
            XCTAssertFalse(ok)
            XCTAssertEqual(vm.error, message)
            XCTAssertTrue(store.servers().isEmpty)
            XCTAssertTrue(backend.tested.isEmpty)
        }
    }

    func testSelectDiscoveredConsentMissingFallsBackToCleartextPrompt() async {
        let httpOnly = PlexServer(id: "h1", name: "LAN", address: lan.url, isLocal: true, connections: [lan])
        let backend = ConnectBackend()
        let vm = makeConnectVM(.consentMissing, backend: backend)
        let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: httpOnly, accessToken: "acc"))
        XCTAssertFalse(ok)
        XCTAssertTrue(vm.needsCleartextConsent)
        XCTAssertTrue(store.servers().isEmpty)
        XCTAssertFalse(consent.hasConsented(host: "192.168.1.10"))
    }

    func testSelectDiscoveredWithoutResolverKeepsLegacyBehaviour() async {
        let backend = ConnectBackend()
        let vm = makeConnectVM(nil, backend: backend)
        let ok = await vm.selectDiscovered(PlexDiscoveredServer(server: discoveredServer(), accessToken: "acc"))
        XCTAssertTrue(ok)
        XCTAssertEqual(store.servers().first?.address, direct.url)
    }

    // MARK: - Écran Serveurs

    func testRefreshStatusShowsDirectRelayOfflineAndKeepsManualOnPing() async {
        let center = NotificationCenter()
        let posts = PostCounter(center)
        store.upsert(discoveredServer(), token: "t1")          // actif (1er)
        store.upsert(manualServer(), token: "t2")
        let backend = ServerBackend()
        backend.ping["man"] = false
        let vm = PlexServersViewModel(store: store, backend: backend, center: center,
                                      settler: settler(.resolved(relay)))
        await vm.refreshStatus()

        let a = vm.servers.first { $0.id == "m1" }
        XCTAssertEqual(a?.status, .relay)
        XCTAssertEqual(a?.server.address, relay.url)           // adresse relue du coffre
        XCTAssertEqual(vm.servers.first { $0.id == "man" }?.status, .offline)
        XCTAssertNil(vm.servers.first { $0.id == "man" }?.issue)
        XCTAssertEqual(posts.count, 1)                         // adresse du serveur ACTIF changée ⇒ signal
        XCTAssertEqual(PlexServersView.statusLabel(.relay), String(localized: "En ligne (relais — débit limité)"))
    }

    func testRefreshStatusDirectAndIssue() async {
        store.upsert(discoveredServer(), token: "t1")
        let backend = ServerBackend()
        let okVM = PlexServersViewModel(store: store, backend: backend, center: NotificationCenter(),
                                        settler: settler(.resolved(direct)))
        await okVM.refreshStatus()
        XCTAssertEqual(okVM.servers.first?.status, .online)

        let failing = PlexServersViewModel(store: store, backend: backend, center: NotificationCenter(),
                                           settler: settler(.identityMismatch))
        await failing.refreshStatus()
        XCTAssertEqual(failing.servers.first?.status, .offline)
        XCTAssertEqual(failing.servers.first?.issue, .identityMismatch)
    }

    func testRemoveRevokesConsentOfEveryConnectionHost() async {
        store.upsert(discoveredServer(), token: "t1")
        consent.grant(host: "192.168.1.10")
        let vm = PlexServersViewModel(store: store, backend: ServerBackend(), center: NotificationCenter())
        vm.attachCleanup(consent: consent, downloads: nil)
        await vm.remove("m1")
        XCTAssertFalse(consent.hasConsented(host: "192.168.1.10"))
    }
}
