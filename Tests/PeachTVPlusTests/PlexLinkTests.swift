import XCTest
@testable import PeachTVPlus

/// Liaison par PIN plex.tv/link (D5) : aucun réseau réel — client factice injecté, attente instantanée.
final class PlexLinkTests: XCTestCase {

    /// Client factice : renvoie `nil` N fois puis un jeton (ou lève une erreur).
    private final class FakeLinkClient: PlexLinkClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _checks = 0
        var pin = PlexLinkPin(id: 42, code: "AB12")
        var tokenAfter: Int?             // nombre de sondes `nil` avant le jeton ; nil = jamais
        var failure: Error?              // levée à chaque sonde si non nil
        var token = "tok-secret"
        var checks: Int { lock.lock(); defer { lock.unlock() }; return _checks }

        /// Section synchrone : `NSLock.lock()` est interdit (noasync) dans une fonction `async`.
        private func bump() -> Int { lock.lock(); defer { lock.unlock() }; _checks += 1; return _checks }

        func createPin() async throws -> PlexLinkPin { pin }
        func checkPin(id: Int) async throws -> String? {
            let n = bump()
            if let failure { throw failure }
            if let after = tokenAfter, n > after { return token }
            return nil
        }
    }

    private let instant: @Sendable (Duration) async throws -> Void = { _ in await Task.yield() }

    // MARK: Parsing

    func testParsePin() {
        let json = #"{"id":123,"code":"ABCD","authToken":null,"expiresIn":1800}"#.data(using: .utf8)!
        XCTAssertEqual(PlexLinkAPI.parsePin(json), PlexLinkPin(id: 123, code: "ABCD"))
        XCTAssertNil(PlexLinkAPI.parseAuthToken(json))
    }

    func testParsePinRejectsIncompleteOrGarbage() {
        XCTAssertNil(PlexLinkAPI.parsePin(Data("{}".utf8)))
        XCTAssertNil(PlexLinkAPI.parsePin(Data(#"{"id":1,"code":""}"#.utf8)))
        XCTAssertNil(PlexLinkAPI.parsePin(Data("pas du json".utf8)))
        XCTAssertNil(PlexLinkAPI.parsePin(Data(#"{"id":"x","code":"AB"}"#.utf8)))
    }

    func testParseAuthTokenOnlyWhenNonEmpty() {
        XCTAssertEqual(PlexLinkAPI.parseAuthToken(Data(#"{"id":1,"code":"A","authToken":"abc"}"#.utf8)), "abc")
        XCTAssertNil(PlexLinkAPI.parseAuthToken(Data(#"{"id":1,"code":"A","authToken":""}"#.utf8)))
        XCTAssertNil(PlexLinkAPI.parseAuthToken(Data(#"{"id":1,"authToken":12}"#.utf8)))
    }

    // MARK: Requêtes : en-têtes, jamais en query

    func testRequestsCarryIdentityInHeadersNotQuery() throws {
        let api = PlexLinkAPI(clientId: "client-xyz", version: "9.9")
        let create = api.makeRequest(url: try XCTUnwrap(PlexLinkAPI.createPinURL()), method: "POST")
        let check = api.makeRequest(url: try XCTUnwrap(PlexLinkAPI.checkPinURL(id: 7)), method: "GET")
        for request in [create, check] {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "client-xyz")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Product"), "PeachTV+")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Plex-Version"), "9.9")
            XCTAssertNil(request.url?.query, "aucune identité/secret en query")
            XCTAssertEqual(request.url?.scheme, "https")
            XCTAssertEqual(request.url?.host, "plex.tv")
        }
        XCTAssertEqual(create.httpMethod, "POST")
        XCTAssertEqual(check.url?.path, "/api/v2/pins/7")
    }

    func testClientIdentifierIsStableAcrossCalls() {
        let suite = "test.plex.link.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PlexClientIdentifier.resolve(in: defaults)
        XCTAssertEqual(PlexLinkAPI(clientId: first).headers()["X-Plex-Client-Identifier"], first)
        XCTAssertEqual(PlexClientIdentifier.resolve(in: defaults), first)
        XCTAssertEqual(PlexLinkAPI().clientId, PlexClientIdentifier.current)
    }

    // MARK: Sondage

    func testPollSucceedsAfterNAttempts() async throws {
        let client = FakeLinkClient()
        client.tokenAfter = 3
        let token = try await PlexLinkPoller.poll(client: client, pinId: 42, sleep: instant)
        XCTAssertEqual(token, "tok-secret")
        XCTAssertEqual(client.checks, 4)
    }

    func testPollTimesOut() async {
        let client = FakeLinkClient()   // jamais lié
        do {
            _ = try await PlexLinkPoller.poll(client: client, pinId: 42,
                                              interval: .seconds(1), timeout: .seconds(5), sleep: instant)
            XCTFail("devait expirer")
        } catch {
            XCTAssertEqual(error as? PlexLinkError, .timedOut)
            XCTAssertEqual(client.checks, 5)
        }
    }

    func testPollStopsOnExpiredPin() async {
        let client = FakeLinkClient()
        client.failure = PlexLinkError.expired
        do {
            _ = try await PlexLinkPoller.poll(client: client, pinId: 42, sleep: instant)
            XCTFail("devait échouer")
        } catch {
            XCTAssertEqual(error as? PlexLinkError, .expired)
            XCTAssertEqual(client.checks, 1)
        }
    }

    func testPollToleratesTransientNetworkFailureThenGivesUp() async {
        let client = FakeLinkClient()
        client.failure = PlexLinkError.network
        do {
            _ = try await PlexLinkPoller.poll(client: client, pinId: 42, sleep: instant)
            XCTFail("devait échouer")
        } catch {
            XCTAssertEqual(error as? PlexLinkError, .network)
            XCTAssertEqual(client.checks, PlexLinkPoller.maxConsecutiveNetworkFailures)
        }
    }

    func testPollCancellationStopsRequests() async {
        let client = FakeLinkClient()   // jamais lié
        let task = Task {
            try await PlexLinkPoller.poll(client: client, pinId: 42, interval: .seconds(1),
                                          timeout: .seconds(300)) { _ in try await Task.sleep(for: .milliseconds(5)) }
        }
        try? await Task.sleep(for: .milliseconds(40))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("devait être annulée")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let after = client.checks
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(client.checks, after, "aucune requête après annulation")
    }

    // MARK: ViewModel

    @MainActor
    func testViewModelLinksAndDeliversTokenOnce() async {
        let client = FakeLinkClient()
        client.tokenAfter = 1
        var received: [String] = []
        let vm = PlexLinkViewModel(client: client, sleep: instant) { received.append($0) }
        vm.start()
        await vm.waitUntilFinished()
        XCTAssertEqual(vm.state, .linked)
        XCTAssertEqual(received, ["tok-secret"])
    }

    @MainActor
    func testViewModelTimeoutShowsFailureAndCanRestart() async {
        let client = FakeLinkClient()
        let vm = PlexLinkViewModel(client: client, interval: .seconds(1), timeout: .seconds(2),
                                   sleep: instant) { _ in }
        vm.start()
        await vm.waitUntilFinished()
        XCTAssertEqual(vm.state, .failed(PlexLinkError.timedOut.frenchMessage))
        client.tokenAfter = 0
        vm.start()
        await vm.waitUntilFinished()
        XCTAssertEqual(vm.state, .linked)
    }

    @MainActor
    func testViewModelExpiredPinMessage() async {
        let client = FakeLinkClient()
        client.failure = PlexLinkError.expired
        let vm = PlexLinkViewModel(client: client, sleep: instant) { _ in }
        vm.start()
        await vm.waitUntilFinished()
        XCTAssertEqual(vm.state, .failed(PlexLinkError.expired.frenchMessage))
    }

    @MainActor
    func testViewModelCancelStopsPollingAndDeliversNothing() async {
        let client = FakeLinkClient()
        var received: [String] = []
        let vm = PlexLinkViewModel(client: client, interval: .seconds(1), timeout: .seconds(300),
                                   sleep: { _ in try await Task.sleep(for: .milliseconds(5)) }) { received.append($0) }
        vm.start()
        try? await Task.sleep(for: .milliseconds(40))
        vm.cancel()
        XCTAssertEqual(vm.state, .idle)
        let after = client.checks
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(client.checks, after)
        XCTAssertTrue(received.isEmpty)
        XCTAssertEqual(vm.state, .idle)
    }

    // MARK: Enchaînement avec la découverte + Keychain

    @MainActor
    func testCompleteLinkStoresAccountTokenAndDiscoversServers() async {
        let store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.link.\(UUID().uuidString)"))
        defer { store.wipeAll() }
        let backend = StubBackend()
        let server = PlexServer(id: "s1", name: "Salon", address: URL(string: "https://example.test:32400")!,
                                isLocal: false)
        backend.found = [PlexDiscoveredServer(server: server, accessToken: "srv-token")]
        let vm = PlexConnectViewModel(store: store, backend: backend, center: NotificationCenter())
        await vm.completeLink(accountToken: "acct-token")
        XCTAssertEqual(store.plexAccountToken, "acct-token")
        XCTAssertEqual(backend.discoveredWith, "acct-token")
        XCTAssertEqual(vm.discovered.map(\.server.id), ["s1"])
        XCTAssertNil(vm.discoveryMessage)
    }

    @MainActor
    func testCompleteLinkWithNoServerGivesClearMessage() async {
        let store = PlexCredentialStore(keychain: KeychainStore(service: "test.plex.link.\(UUID().uuidString)"))
        defer { store.wipeAll() }
        let backend = StubBackend()
        let vm = PlexConnectViewModel(store: store, backend: backend, center: NotificationCenter())
        await vm.completeLink(accountToken: "acct-token")
        XCTAssertTrue(vm.discovered.isEmpty)
        XCTAssertNotNil(vm.discoveryMessage)
    }

    private final class StubBackend: PlexConnectBackend, @unchecked Sendable {
        var found: [PlexDiscoveredServer] = []
        private(set) var discoveredWith: String?
        func testConnection(server: PlexServer, token: String) async throws {}
        func discover(accountToken: String) async throws -> [PlexDiscoveredServer] {
            discoveredWith = accountToken
            return found
        }
    }
}
