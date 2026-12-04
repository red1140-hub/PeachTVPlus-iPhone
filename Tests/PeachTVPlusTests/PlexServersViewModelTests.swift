import XCTest
@testable import PeachTVPlus

/// `PlexServersViewModel` : vrai `PlexCredentialStore` (Keychain isolé par test) + backend factice.
@MainActor
final class PlexServersViewModelTests: XCTestCase {

    private final class FakeBackend: PlexServerBackend, @unchecked Sendable {
        var librariesResult: Result<[PlexLibrary], Error> = .success([])
        var pingResult: [String: Bool] = [:]
        private(set) var requestedServerIds: [String] = []

        func libraries(for server: PlexServer, token: String) async throws -> [PlexLibrary] {
            requestedServerIds.append(server.id)
            return try librariesResult.get()
        }
        func ping(server: PlexServer, token: String) async -> Bool {
            pingResult[server.id] ?? true
        }
    }

    /// Compte les signaux de bascule (classe `@unchecked Sendable` : le bloc d'observation est `@Sendable`).
    private final class SignalCounter: @unchecked Sendable {
        private(set) var count = 0
        private var observer: NSObjectProtocol?
        private let center: NotificationCenter
        init(_ center: NotificationCenter) {
            self.center = center
            observer = center.addObserver(forName: .plexActiveServerDidChange, object: nil, queue: nil) { [weak self] _ in
                self?.count += 1
            }
        }
        func stop() { if let observer { center.removeObserver(observer) } }
    }

    private var store: PlexCredentialStore!
    private var backend: FakeBackend!
    private var center: NotificationCenter!

    override func setUp() {
        super.setUp()
        store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.srv.\(UUID().uuidString)"))
        backend = FakeBackend()
        center = NotificationCenter()
    }

    override func tearDown() {
        store.wipeAll()
        store = nil
        backend = nil
        center = nil
        super.tearDown()
    }

    private func server(_ id: String) -> PlexServer {
        PlexServer(id: id, name: "Serveur \(id)", address: URL(string: "https://\(id).example:32400")!, isLocal: false)
    }

    private func lib(_ id: String, _ type: PlexLibraryKind = .movie) -> PlexLibrary {
        PlexLibrary(id: id, title: "Bib \(id)", type: type)
    }

    private func makeVM() -> PlexServersViewModel {
        PlexServersViewModel(store: store, backend: backend, center: center)
    }

    func testNilStoreGivesEmptyCoherentState() async {
        let vm = PlexServersViewModel(store: nil, backend: backend, center: center)
        await vm.load()
        await vm.refreshStatus()
        XCTAssertTrue(vm.servers.isEmpty)
        XCTAssertNil(vm.activeServerId)
        XCTAssertEqual(vm.phase, .idle)
    }

    func testServersReflectStoreAndActive() async {
        store.upsert(server("a"), token: "T1")
        store.upsert(server("b"), token: "T2")
        let vm = makeVM()
        XCTAssertEqual(vm.servers.map(\.id), ["a", "b"])
        XCTAssertEqual(vm.activeServerId, "a")          // 1er serveur = actif
    }

    func testSetActiveUpdatesStoreEmitsSignalAndReloadsLibraries() async {
        store.upsert(server("a"), token: "T1")
        store.upsert(server("b"), token: "T2")
        backend.librariesResult = .success([lib("1"), lib("2", .show)])
        let vm = makeVM()
        let signals = SignalCounter(center)
        defer { signals.stop() }

        await vm.setActive("b")

        XCTAssertEqual(store.activeServerId, "b")
        XCTAssertEqual(vm.activeServerId, "b")
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(backend.requestedServerIds, ["b"])
        XCTAssertEqual(vm.libraries.map(\.id), ["1", "2"])
        XCTAssertEqual(vm.phase, .loaded)
    }

    func testSetActiveOnAlreadyActiveOrUnknownDoesNothing() async {
        store.upsert(server("a"), token: "T1")
        let vm = makeVM()
        let signals = SignalCounter(center)
        defer { signals.stop() }

        await vm.setActive("a")
        await vm.setActive("inconnu")

        XCTAssertEqual(signals.count, 0)
        XCTAssertEqual(store.activeServerId, "a")
        XCTAssertTrue(backend.requestedServerIds.isEmpty)
    }

    func testLibrariesFilteredToMovieAndShowOnlyAndEmptyPhase() async {
        store.upsert(server("a"), token: "T1")
        let vm = makeVM()
        backend.librariesResult = .success([lib("1"), lib("2", .show)])
        await vm.load()
        XCTAssertEqual(vm.libraries.map(\.id), ["1", "2"])

        backend.librariesResult = .success([])
        await vm.loadLibraries()
        XCTAssertTrue(vm.libraries.isEmpty)
        XCTAssertEqual(vm.phase, .empty)
    }

    func testTokenExpiredGivesDistinctPhase() async {
        store.upsert(server("a"), token: "T1")
        let vm = makeVM()
        backend.librariesResult = .failure(PlexError.tokenExpired)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)
        XCTAssertTrue(vm.libraries.isEmpty)

        backend.librariesResult = .failure(PlexError.http(500))
        await vm.loadLibraries()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
    }

    func testNonPlexErrorGivesGenericError() async {
        struct Boom: Error {}
        store.upsert(server("a"), token: "T1")
        let vm = makeVM()
        backend.librariesResult = .failure(Boom())
        await vm.load()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
    }

    func testNoServerGivesIdlePhase() async {
        let vm = makeVM()
        await vm.load()
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertTrue(vm.servers.isEmpty)
    }

    func testRemoveNonActiveServerKeepsActiveAndSendsNoSignal() async {
        store.upsert(server("a"), token: "T1")
        store.upsert(server("b"), token: "T2")
        let vm = makeVM()
        let signals = SignalCounter(center)
        defer { signals.stop() }

        await vm.remove("b")

        XCTAssertEqual(vm.servers.map(\.id), ["a"])
        XCTAssertEqual(vm.activeServerId, "a")
        XCTAssertNil(store.token(for: "b"))
        XCTAssertEqual(signals.count, 0)
    }

    func testRemoveActiveServerFallsBackAndSignalsAndReloads() async {
        store.upsert(server("a"), token: "T1")
        store.upsert(server("b"), token: "T2")
        backend.librariesResult = .success([lib("9")])
        let vm = makeVM()
        let signals = SignalCounter(center)
        defer { signals.stop() }

        await vm.remove("a")

        XCTAssertEqual(vm.servers.map(\.id), ["b"])
        XCTAssertEqual(vm.activeServerId, "b")
        XCTAssertEqual(store.activeServerId, "b")
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(backend.requestedServerIds, ["b"])
        XCTAssertEqual(vm.libraries.map(\.id), ["9"])
    }

    func testRemoveLastServerEmptiesEverything() async {
        store.upsert(server("a"), token: "T1")
        backend.librariesResult = .success([lib("1")])
        let vm = makeVM()
        await vm.load()
        await vm.remove("a")
        XCTAssertTrue(vm.servers.isEmpty)
        XCTAssertNil(vm.activeServerId)
        XCTAssertTrue(vm.libraries.isEmpty)
        XCTAssertEqual(vm.phase, .idle)
    }

    func testRefreshStatusMarksOfflineWhenPingFails() async {
        store.upsert(server("a"), token: "T1")
        store.upsert(server("b"), token: "T2")
        backend.pingResult = ["a": true, "b": false]
        let vm = makeVM()
        XCTAssertEqual(vm.servers.map(\.status), [.checking, .checking])
        await vm.refreshStatus()
        XCTAssertEqual(vm.servers.first { $0.id == "a" }?.status, .online)
        XCTAssertEqual(vm.servers.first { $0.id == "b" }?.status, .offline)
    }
}
