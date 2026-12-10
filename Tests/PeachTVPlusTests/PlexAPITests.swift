import XCTest
@testable import PeachTVPlus

/// Couche réseau Plex (via `MockURLProtocol`) : décodage, erreurs typées, en-têtes, URL acteur.
final class PlexAPITests: XCTestCase {

    private let server = PlexServer(id: "srv1", name: "Salon",
                                    address: URL(string: "https://192-168-1-5.abc123.plex.direct:32400")!,
                                    isLocal: true)

    private func makeAPI() -> PlexAPI {
        PlexAPI(builder: PlexURLBuilder(server: server, token: "TKN"),
                token: "TKN", clientId: "CLIENT-1", session: MockURLProtocol.session())
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Consentement HTTP à l'envoi

    private func makeHTTPAPI(consent: CleartextConsent) -> PlexAPI {
        let http = PlexServer(id: "h", name: "Local",
                              address: URL(string: "http://192.168.1.5:32400")!, isLocal: true)
        return PlexAPI(builder: PlexURLBuilder(server: http, token: "TKN"),
                       token: "TKN", clientId: "CLIENT-1",
                       session: MockURLProtocol.session(), consent: consent)
    }

    func testHTTPWithoutConsentThrowsBeforeAnyRequest() async {
        let suite = "test.plexapi.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var requested = false
        MockURLProtocol.handler = { request in
            requested = true
            throw URLError(.badServerResponse)
        }
        do {
            _ = try await makeHTTPAPI(consent: CleartextConsent(defaults: defaults)).hubs()
            XCTFail("HTTP sans consentement doit être refusé")
        } catch {
            XCTAssertEqual(error as? PlexError, .transport("connexion non chiffrée non autorisée"))
        }
        XCTAssertFalse(requested)
    }

    func testHTTPWithConsentPassesAndHTTPSNeedsNone() async throws {
        let suite = "test.plexapi.consent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let consent = CleartextConsent(defaults: defaults)
        consent.grant(host: "192.168.1.5")
        MockURLProtocol.respond(json: #"{"MediaContainer":{}}"#)
        _ = try await makeHTTPAPI(consent: consent).hubs()
        // HTTPS : aucun consentement requis (consentement vide, session mockée).
        _ = try await PlexAPI(builder: PlexURLBuilder(server: server, token: "TKN"),
                              token: "TKN", clientId: "C", session: MockURLProtocol.session(),
                              consent: CleartextConsent(defaults: defaults)).hubs()
    }

    func testHubsParsesContainer() async throws {
        MockURLProtocol.respond(json: """
        {"MediaContainer":{"Hub":[{"hubIdentifier":"home.continue","title":"Continuer à regarder",
        "Metadata":[{"ratingKey":"10","type":"movie","title":"Film A"}]}]}}
        """)
        let container = try await makeAPI().hubs()
        XCTAssertEqual(container.hubs.count, 1)
        XCTAssertEqual(PlexMapping.hubs(container).first?.items.first?.title, "Film A")
    }

    func testEmptyContainerGivesEmptyArrays() async throws {
        MockURLProtocol.respond(json: #"{"MediaContainer":{}}"#)
        let container = try await makeAPI().hubs()
        XCTAssertTrue(container.hubs.isEmpty)
        XCTAssertTrue(container.metadata.isEmpty)
    }

    func test401MapsToTokenExpired() async {
        MockURLProtocol.respond(statusCode: 401, json: "{}")
        do {
            _ = try await makeAPI().hubs()
            XCTFail("401 doit lever une erreur")
        } catch {
            XCTAssertEqual(error as? PlexError, .tokenExpired)
        }
    }

    func test403MapsToAccessDeniedNotTokenExpired() async {
        MockURLProtocol.respond(statusCode: 403, json: "{}")
        do {
            _ = try await makeAPI().librarySections()
            XCTFail("403 doit lever une erreur")
        } catch {
            XCTAssertEqual(error as? PlexError, .accessDenied(403))
            XCTAssertNotEqual(error as? PlexError, .tokenExpired)
        }
    }

    func test402And451MapToAccessDenied() async {
        for code in [402, 451] {
            MockURLProtocol.respond(statusCode: code, json: "{}")
            do {
                _ = try await makeAPI().hubs()
                XCTFail("\(code) doit lever une erreur")
            } catch {
                XCTAssertEqual(error as? PlexError, .accessDenied(code))
            }
        }
    }

    func testFromServerStatusTable() {
        XCTAssertEqual(PlexError.fromServerStatus(401), .tokenExpired)
        XCTAssertEqual(PlexError.fromServerStatus(402), .accessDenied(402))
        XCTAssertEqual(PlexError.fromServerStatus(403), .accessDenied(403))
        XCTAssertEqual(PlexError.fromServerStatus(451), .accessDenied(451))
        XCTAssertNil(PlexError.fromServerStatus(404))
        XCTAssertNil(PlexError.fromServerStatus(500))
    }

    func testAccessDeniedMessageIsFrenchWithoutSecretNorCorrectAction() {
        let message = PlexError.accessDenied(403).frenchMessage
        XCTAssertTrue(message.contains("abonnement Plex"))
        XCTAssertFalse(message.contains("TKN"))
        XCTAssertNotEqual(message, PlexError.tokenExpired.frenchMessage)
    }

    func testDefaultSortIsAddedAt() {
        XCTAssertEqual(PlexSort.defaultSort, .addedAt)
        XCTAssertEqual(PlexSort.defaultSort.queryValue, "addedAt:desc")
    }

    func test500MapsToHTTPError() async {
        MockURLProtocol.respond(statusCode: 500, json: "{}")
        do {
            _ = try await makeAPI().hubs()
            XCTFail("500 doit lever une erreur")
        } catch {
            XCTAssertEqual(error as? PlexError, .http(500))
        }
    }

    func testTransportFailureIsTypedAndMessageHasNoToken() async {
        MockURLProtocol.fail(URLError(.serverCertificateUntrusted))
        do {
            _ = try await makeAPI().hubs()
            XCTFail("la panne réseau doit remonter")
        } catch {
            guard case .transport(let reason)? = error as? PlexError else {
                return XCTFail("attendu .transport")
            }
            XCTAssertEqual(reason, "certificat non valide")      // Review Focus #1 : échec propre
            XCTAssertFalse((error as? PlexError)!.frenchMessage.contains("TKN"))
        }
    }

    func testPingTrueOn200FalseOnError() async {
        MockURLProtocol.respond(json: #"{"MediaContainer":{}}"#)
        let ok = await makeAPI().ping()
        XCTAssertTrue(ok)
        MockURLProtocol.respond(statusCode: 401, json: "{}")
        let denied = await makeAPI().ping()
        XCTAssertFalse(denied)
        MockURLProtocol.fail(URLError(.notConnectedToInternet))
        let offline = await makeAPI().ping()
        XCTAssertFalse(offline)
    }

    func testRequestsCarryRequiredHeaders() async throws {
        var captured: URLRequest?
        MockURLProtocol.handler = { request in
            captured = request
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: nil)!
            return (response, Data(#"{"MediaContainer":{}}"#.utf8))
        }
        _ = try await makeAPI().hubs()
        XCTAssertEqual(captured?.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(captured?.value(forHTTPHeaderField: "X-Plex-Token"), "TKN")
        XCTAssertEqual(captured?.value(forHTTPHeaderField: "X-Plex-Client-Identifier"), "CLIENT-1")
    }

    func testActorTitlesRequestHitsSectionAllWithActorParam() async throws {
        var captured: URL?
        MockURLProtocol.handler = { request in
            captured = request.url
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: nil)!
            return (response, Data(#"{"MediaContainer":{}}"#.utf8))
        }
        _ = try await makeAPI().actorTitles(sectionKey: "3", tagKey: "4001")
        let url = try XCTUnwrap(captured)
        XCTAssertEqual(url.path, "/library/sections/3/all")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "actor" }?.value, "4001")
    }

    func testPostTimelineNeverThrowsOnFailure() async {
        MockURLProtocol.fail(URLError(.timedOut))
        await makeAPI().postTimeline(ratingKey: "10", timeMs: 5000, state: .playing, durationMs: 90000)
    }
}
