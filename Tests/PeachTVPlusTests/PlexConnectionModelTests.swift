import XCTest
@testable import PeachTVPlus

/// D4a : découverte enrichie (mapping), persistance rétro-compatible (coffre), URL `resources`.
final class PlexConnectionMappingTests: XCTestCase {

    private func decode(_ json: String) throws -> ResourcesDTO {
        try JSONDecoder().decode(ResourcesDTO.self, from: Data(json.utf8))
    }

    private func device(_ connections: String) -> String {
        """
        [{"name":"Srv","clientIdentifier":"id1","provides":"server","accessToken":"ACC","connections":[\(connections)]}]
        """
    }

    func testConnectionsSortedLocalThenPlexDirectThenOtherDirectThenRelay() throws {
        let dto = try decode(device("""
        {"uri":"https://relay.example:8443","local":false,"relay":true},
        {"uri":"https://203.0.113.9:32400","local":false,"relay":false},
        {"uri":"https://203-0-113-9.id1.plex.direct:32400","local":false,"relay":false},
        {"uri":"https://192-168-1-5.id1.plex.direct:32400","local":true,"relay":false}
        """))
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.connections.map { $0.url.host }, [
            "192-168-1-5.id1.plex.direct",
            "203-0-113-9.id1.plex.direct",
            "203.0.113.9",
            "relay.example"])
        XCTAssertEqual(server.connections.map(\.isRelay), [false, false, false, true])
        XCTAssertEqual(server.connections.first?.isLocal, true)
        // `address` = valeur initiale via bestConnection (locale directe).
        XCTAssertEqual(server.address.host, "192-168-1-5.id1.plex.direct")
        XCTAssertTrue(server.isLocal)
    }

    func testHttpRelaysAreFilteredButHttpDirectsAreKept() throws {
        let dto = try decode(device("""
        {"uri":"http://relay.example:8080","local":false,"relay":true},
        {"uri":"http://192.168.1.5:32400","local":true,"relay":false},
        {"uri":"https://relay2.example:8443","local":false,"relay":true}
        """))
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.connections.map { $0.url.absoluteString },
                       ["http://192.168.1.5:32400", "https://relay2.example:8443"])
    }

    func testServerWithOnlyHttpRelayIsDropped() throws {
        let dto = try decode(device(#"{"uri":"http://relay.example","local":false,"relay":true}"#))
        XCTAssertTrue(PlexMapping.servers(dto).isEmpty)
    }

    func testBestConnectionNeverSelectsRelayWhenADirectExists() throws {
        let dto = try decode(device("""
        {"uri":"https://relay.example:8443","local":false,"relay":true},
        {"uri":"https://203.0.113.9:32400","local":false,"relay":false}
        """))
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.address.host, "203.0.113.9")
        XCTAssertFalse(server.isLocal)
    }

    func testRelayOnlyServerStartsOnRelayAddress() throws {
        let dto = try decode(device(#"{"uri":"https://relay.example:8443","local":false,"relay":true}"#))
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.address.host, "relay.example")
        XCTAssertEqual(server.connections.count, 1)
        XCTAssertTrue(server.connections[0].isRelay)
    }

    func testDuplicatesAreMergedAndLocalFlagKept() throws {
        let dto = try decode(device("""
        {"uri":"https://203.0.113.9:32400","local":false,"relay":false},
        {"uri":"https://203.0.113.9:32400/","local":true,"relay":false},
        {"uri":"HTTPS://203.0.113.9:32400","local":false,"relay":false}
        """))
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.connections.count, 1)
        XCTAssertTrue(server.connections[0].isLocal)
    }

    func testDefaultPortsAreNormalizedForDedup() throws {
        let dto = try decode(device("""
        {"uri":"https://h.example","local":false,"relay":false},
        {"uri":"https://h.example:443","local":false,"relay":false}
        """))
        XCTAssertEqual(try XCTUnwrap(PlexMapping.servers(dto).first).connections.count, 1)
    }

    func testUrlsWithEmbeddedCredentialsAndOtherSchemesAreDropped() throws {
        let dto = try decode(device("""
        {"uri":"https://user:pass@h.example:32400","local":false,"relay":false},
        {"uri":"ftp://h.example","local":false,"relay":false},
        {"uri":"https://ok.example:32400","local":false,"relay":false}
        """))
        XCTAssertEqual(try XCTUnwrap(PlexMapping.servers(dto).first).connections.map { $0.url.host }, ["ok.example"])
    }

    func testProtocolFieldIsDecodedAndTolerant() throws {
        let dto = try decode(device("""
        {"protocol":"https","uri":"https://a.example","local":false,"relay":false},
        {"protocol":123,"uri":"https://b.example","local":"oui","relay":false}
        """))
        let conns = try XCTUnwrap(dto.devices.first).connections
        XCTAssertEqual(conns.count, 2)                          // un champ mal typé n'écarte pas la connexion
        XCTAssertEqual(conns[0].proto, "https")
        XCTAssertNil(conns[1].proto)
    }

    func testExistingFixtureNowExposesAllValidConnections() throws {
        let dto = try JSONDecoder().decode(ResourcesDTO.self, from: Fixtures.plexResources)
        let server = try XCTUnwrap(PlexMapping.servers(dto).first)
        XCTAssertEqual(server.connections.count, 2)             // relais https + locale ; « ftp » écarté
        XCTAssertEqual(server.connections.first?.isLocal, true)
        XCTAssertEqual(server.connections.last?.isRelay, true)
    }

    func testResourcesURLAsksForRelayAndCarriesNoToken() throws {
        let url = try XCTUnwrap(PlexTVAPI.resourcesURL())
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "https")
        XCTAssertEqual(comps.host, "plex.tv")
        XCTAssertEqual(comps.path, "/api/v2/resources")
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["includeRelay"], "1")
        XCTAssertEqual(items["includeHttps"], "1")
        XCTAssertNil(items["X-Plex-Token"])
    }

    func testEndpointKey() {
        XCTAssertEqual(PlexConnection.endpointKey(URL(string: "HTTPS://H.Example")!), "https://h.example:443")
        XCTAssertEqual(PlexConnection.endpointKey(URL(string: "http://h.example")!), "http://h.example:80")
        XCTAssertNil(PlexConnection.endpointKey(URL(string: "ftp://h.example")!))
    }
}

final class PlexCredentialStoreConnectionsTests: XCTestCase {

    private var store: PlexCredentialStore!
    private var keychain: KeychainStore!

    override func setUp() {
        super.setUp()
        keychain = KeychainStore(service: "test.plexconn.\(UUID().uuidString)")
        store = PlexCredentialStore(keychain: keychain)
    }

    override func tearDown() {
        store.wipeAll()
        store = nil
        keychain = nil
        super.tearDown()
    }

    private let direct = PlexConnection(url: URL(string: "https://203.0.113.9:32400")!, isLocal: false, isRelay: false)
    private let relay = PlexConnection(url: URL(string: "https://relay.example:8443")!, isLocal: false, isRelay: true)
    private let lan = PlexConnection(url: URL(string: "http://192.168.1.5:32400")!, isLocal: true, isRelay: false)

    private func server(connections: [PlexConnection]) -> PlexServer {
        PlexServer(id: "a", name: "A", address: direct.url, isLocal: false, connections: connections)
    }

    func testLegacyBlobWithoutConnectionsReadsBackWithoutLoss() throws {
        let v1 = #"{"activeId":"a","servers":[{"id":"a","name":"Ancien","address":"https://h.example:32400","isLocal":true},{"id":"b","name":"B","address":"http://10.0.0.2:32400","isLocal":false}]}"#
        try keychain.set(Data(v1.utf8), account: "servers.v1")
        let servers = store.servers()
        XCTAssertEqual(servers.map(\.id), ["a", "b"])
        XCTAssertEqual(servers[0].name, "Ancien")
        XCTAssertEqual(servers[0].address.absoluteString, "https://h.example:32400")
        XCTAssertTrue(servers[0].isLocal)
        XCTAssertTrue(servers[0].connections.isEmpty)
        XCTAssertEqual(store.activeServerId, "a")
        // Le blob n'a pas été réinitialisé.
        XCTAssertEqual(store.servers().count, 2)
    }

    func testConnectionsRoundTrip() {
        let s = server(connections: [lan, direct, relay])
        store.upsert(s, token: "TKN")
        XCTAssertEqual(PlexCredentialStore(keychain: keychain).servers(), [s])
    }

    func testTokenNeverInBlobEvenWithConnections() throws {
        store.upsert(server(connections: [direct, relay]), token: "SECRET-TOKEN-XYZ")
        store.updateAddress(serverId: "a", to: relay.url)
        let blob = try XCTUnwrap(try keychain.get(account: "servers.v1"))
        let text = String(decoding: blob, as: UTF8.self)
        XCTAssertFalse(text.contains("SECRET-TOKEN-XYZ"))
        XCTAssertFalse(text.lowercased().contains("token"))
        XCTAssertEqual(store.token(for: "a"), "SECRET-TOKEN-XYZ")   // le jeton, lui, est intact
    }

    func testUpdateAddressSwitchesToKnownConnectionAndKeepsList() {
        store.upsert(server(connections: [lan, direct, relay]), token: "T")
        XCTAssertTrue(store.updateAddress(serverId: "a", to: relay.url))
        let s = store.servers()[0]
        XCTAssertEqual(s.address, relay.url)
        XCTAssertFalse(s.isLocal)
        XCTAssertEqual(s.connections, [lan, direct, relay])
        XCTAssertTrue(store.updateAddress(serverId: "a", to: lan.url))
        XCTAssertTrue(store.servers()[0].isLocal)                    // isLocal suit la connexion retenue
        XCTAssertEqual(store.token(for: "a"), "T")
    }

    func testUpdateAddressRefusesUnknownHostAndUnknownServer() {
        store.upsert(server(connections: [direct, relay]), token: "T")
        XCTAssertFalse(store.updateAddress(serverId: "a", to: URL(string: "https://evil.example:32400")!))
        XCTAssertFalse(store.updateAddress(serverId: "zzz", to: direct.url))
        XCTAssertFalse(store.updateAddress(serverId: "a", to: URL(string: "ftp://203.0.113.9")!))
        XCTAssertEqual(store.servers()[0].address, direct.url)       // inchangé
    }

    func testUpdateAddressOnManualServerOnlyAcceptsItsOwnAddress() {
        let manual = PlexServer(id: "m", name: "M", address: URL(string: "https://manual.example:32400")!, isLocal: false)
        store.upsert(manual, token: "T")
        XCTAssertTrue(store.updateAddress(serverId: "m", to: manual.address))
        XCTAssertFalse(store.updateAddress(serverId: "m", to: URL(string: "https://other.example")!))
    }

    func testUpdatedAddressSurvivesReopen() {
        store.upsert(server(connections: [direct, relay]), token: "T")
        store.updateAddress(serverId: "a", to: relay.url)
        XCTAssertEqual(PlexCredentialStore(keychain: keychain).servers()[0].address, relay.url)
    }

    func testHttpRelayInBlobIsIgnoredOnRead() throws {
        let blob = #"{"activeId":"a","servers":[{"id":"a","name":"A","address":"https://h.example","isLocal":false,"connections":[{"url":"http://relay.example","isLocal":false,"isRelay":true},{"url":"https://ok.example","isLocal":false,"isRelay":false}]}]}"#
        try keychain.set(Data(blob.utf8), account: "servers.v1")
        XCTAssertEqual(store.servers()[0].connections.map { $0.url.host }, ["ok.example"])
    }
}
