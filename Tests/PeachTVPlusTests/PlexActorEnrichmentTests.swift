import XCTest
@testable import PeachTVPlus

/// URLProtocol factice dédié au service de métadonnées Plex (enregistre les requêtes, gère redirections).
final class PlexPeopleStubProtocol: URLProtocol {
    enum Route {
        case ok(Data, status: Int)
        case redirect(to: String)
    }
    nonisolated(unsafe) static var route: Route = .ok(Data(), status: 200)
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.append(request)
        switch Self.route {
        case .ok(let data, let status):
            let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                    headerFields: ["Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let r = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: r)
        }
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [PlexPeopleStubProtocol.self]
        return URLSession(configuration: cfg)
    }
}

final class PlexPeopleAPITests: XCTestCase {
    private let json = #"""
    {"MediaContainer":{"Metadata":[{"title":"Ana Test","thumb":"https://metadata-static.plex.tv/a/b.jpg",
    "summary":"Bio **gras** <b>x</b>","birthday":"1970-01-01","deathday":"2020-02-29"}]}}
    """#

    override func setUp() {
        super.setUp()
        PlexPeopleStubProtocol.requests = []
        PlexPeopleStubProtocol.route = .ok(Data(json.utf8), status: 200)
    }

    private func api() -> PlexPeopleAPI { PlexPeopleAPI(clientId: "CLIENT-1", session: PlexPeopleStubProtocol.session()) }

    func testTagKeyValidation() {
        XCTAssertTrue(PlexPeopleAPI.isValidTagKey("5d77683f4cde60001f2f8a1c"))
        XCTAssertTrue(PlexPeopleAPI.isValidTagKey("a_B-9"))
        XCTAssertTrue(PlexPeopleAPI.isValidTagKey(String(repeating: "a", count: 64)))
        XCTAssertFalse(PlexPeopleAPI.isValidTagKey(""))
        XCTAssertFalse(PlexPeopleAPI.isValidTagKey(String(repeating: "a", count: 65)))
        for bad in ["a/b", "../x", "a?b=1", "a b", "a%2Fb", "é", "a#b", "a\nb", "a.b"] {
            XCTAssertFalse(PlexPeopleAPI.isValidTagKey(bad), bad)
        }
        XCTAssertNil(PlexPeopleAPI.requestURL(tagKey: "../x"))
    }

    func testExactHostPathAndOnlyThreeHeaders() async throws {
        let profile = await api().person(tagKey: "abc123", accountToken: "ACCT")
        XCTAssertEqual(profile?.name, "Ana Test")
        let req = try XCTUnwrap(PlexPeopleStubProtocol.requests.first)
        XCTAssertEqual(req.url?.scheme, "https")
        XCTAssertEqual(req.url?.host, "discover.provider.plex.tv")
        XCTAssertEqual(req.url?.path, "/library/people/abc123")
        XCTAssertNil(req.url?.query)
        let headers = req.allHTTPHeaderFields ?? [:]
        XCTAssertEqual(headers["Accept"], "application/json")
        XCTAssertEqual(headers["X-Plex-Client-Identifier"], "CLIENT-1")
        XCTAssertEqual(headers["X-Plex-Token"], "ACCT")
        // Aucun autre en-tête applicatif (pas d'email / nom / serveur…).
        let plex = Set(headers.keys.filter { $0.lowercased().hasPrefix("x-") })
        XCTAssertEqual(plex, ["X-Plex-Client-Identifier", "X-Plex-Token"])
        XCTAssertNil(req.httpBody)
        XCTAssertEqual(req.httpMethod, "GET")
    }

    func testProfileIsBoundedAndParsedInUTC() async {
        let profile = await api().person(tagKey: "abc123", accountToken: "ACCT")
        XCTAssertEqual(profile?.summary, "Bio **gras** <b>x</b>")      // texte brut conservé, jamais interprété
        XCTAssertEqual(profile?.thumbURL?.host, "metadata-static.plex.tv")
        XCTAssertNotNil(profile?.birthday)
        XCTAssertNotNil(profile?.deathday)
    }

    func testSummaryTruncatedTo4000() {
        let long = String(repeating: "é", count: 9000)
        let data = Data(#"{"MediaContainer":{"Metadata":[{"title":"A","summary":"\#(long)"}]}}"#.utf8)
        XCTAssertEqual(PlexPeopleAPI.profile(from: data)?.summary?.count, 4000)
    }

    func testInvalidTagKeyOrEmptyTokenMakesNoCall() async {
        let a = api()
        let r1 = await a.person(tagKey: "../etc", accountToken: "ACCT")
        let r2 = await a.person(tagKey: "abc", accountToken: "")
        XCTAssertNil(r1)
        XCTAssertNil(r2)
        XCTAssertTrue(PlexPeopleStubProtocol.requests.isEmpty)
    }

    func testRedirectIsRefused() async {
        PlexPeopleStubProtocol.route = .redirect(to: "https://evil.example/steal")
        let profile = await api().person(tagKey: "abc123", accountToken: "ACCT")
        XCTAssertNil(profile)
        XCTAssertEqual(PlexPeopleStubProtocol.requests.count, 1)                   // la cible n'est jamais jointe
        XCTAssertEqual(PlexPeopleStubProtocol.requests.first?.url?.host, "discover.provider.plex.tv")
    }

    func testTooLargeResponseRejected() async {
        PlexPeopleStubProtocol.route = .ok(Data(repeating: 0x20, count: PlexPeopleAPI.maxBytes + 1), status: 200)
        let profile = await api().person(tagKey: "abc123", accountToken: "ACCT")
        XCTAssertNil(profile)
    }

    func testErrorStatusesGiveNil() async {
        for code in [401, 404, 500] {
            PlexPeopleStubProtocol.route = .ok(Data(json.utf8), status: code)
            let profile = await api().person(tagKey: "abc123", accountToken: "ACCT")
            XCTAssertNil(profile, "\(code)")
        }
    }

    func testGarbageAndEmptyAreNil() {
        XCTAssertNil(PlexPeopleAPI.profile(from: Data()))
        XCTAssertNil(PlexPeopleAPI.profile(from: Data("pas du json".utf8)))
        XCTAssertNil(PlexPeopleAPI.profile(from: Data(#"{"MediaContainer":{}}"#.utf8)))
        XCTAssertNil(PlexPeopleAPI.profile(from: Data(#"{"MediaContainer":{"Metadata":[{"title":3}]}}"#.utf8)))
    }
}

final class PlexPersonProfileServiceTests: XCTestCase {
    override func setUp() {
        super.setUp()
        PlexPeopleStubProtocol.requests = []
        PlexPeopleStubProtocol.route = .ok(Data(#"{"MediaContainer":{"Metadata":[{"title":"Ana"}]}}"#.utf8), status: 200)
    }

    private func service(token: String?, optedIn: Bool) -> PlexPersonProfileService {
        PlexPersonProfileService(api: PlexPeopleAPI(clientId: "C", session: PlexPeopleStubProtocol.session()),
                                 accountToken: { token }, optedIn: { optedIn })
    }

    func testNoAccountTokenMeansNoExternalCall() async {
        let s = service(token: nil, optedIn: true)
        XCTAssertFalse(s.isEnabled)
        let p = await s.profile(tagKey: "abc")
        XCTAssertNil(p)
        XCTAssertTrue(PlexPeopleStubProtocol.requests.isEmpty)
    }

    func testOptInOffMeansNoExternalCallEvenWithToken() async {
        let s = service(token: "ACCT", optedIn: false)
        XCTAssertFalse(s.isEnabled)
        let p = await s.profile(tagKey: "abc")
        XCTAssertNil(p)
        XCTAssertTrue(PlexPeopleStubProtocol.requests.isEmpty)
    }

    func testOptInAndTokenCallsOnceThenCachesAndClears() async {
        let s = service(token: "ACCT", optedIn: true)
        XCTAssertTrue(s.isEnabled)
        let first = await s.profile(tagKey: "abc")
        let second = await s.profile(tagKey: "abc")
        XCTAssertEqual(first?.name, "Ana")
        XCTAssertEqual(second, first)
        XCTAssertEqual(PlexPeopleStubProtocol.requests.count, 1)       // 2e lecture = cache mémoire
        s.clearCache()
        _ = await s.profile(tagKey: "abc")
        XCTAssertEqual(PlexPeopleStubProtocol.requests.count, 2)       // purge ⇒ nouvel appel
    }

    func testOptInDefaultsToOff() {
        let d = UserDefaults(suiteName: "plex.optin.\(UUID().uuidString)")!
        XCTAssertFalse(PlexActorMetadataOptIn.isOn(d))
        d.set(true, forKey: PlexActorMetadataOptIn.key)
        XCTAssertTrue(PlexActorMetadataOptIn.isOn(d))
        PlexActorMetadataOptIn.reset(d)
        XCTAssertFalse(PlexActorMetadataOptIn.isOn(d))
    }
}

final class PlexRemoteImagePolicyTests: XCTestCase {
    func testAccepted() {
        for s in ["https://metadata-static.plex.tv/a/b.jpg", "https://plex.tv/x.png",
                  "https://image.plex.tv:443/p", "HTTPS://Metadata-Static.Plex.TV/a"] {
            XCTAssertNotNil(PlexRemoteImagePolicy.accept(s), s)
        }
    }

    func testRejected() {
        for s in ["http://metadata-static.plex.tv/a", "https://evil.com/plex.tv", "https://plex.tv.evil.com/a",
                  "https://notplex.tv/a", "https://user@metadata-static.plex.tv/a",
                  "https://u:p@plex.tv/a", "https://plex.tv:8443/a", "ftp://plex.tv/a", "//plex.tv/a",
                  "/library/metadata/1/thumb", "", "https://.plex.tv/a", "https://a.plex.tv/a?X-Plex-Token=SECRET",
                  "javascript:alert(1)", "https://evil.com/?u=https://plex.tv/a"] {
            XCTAssertNil(PlexRemoteImagePolicy.accept(s), s)
        }
        XCTAssertNil(PlexRemoteImagePolicy.accept(nil))
    }
}

final class PlexPersonDatesTests: XCTestCase {
    func testParseStrict() {
        XCTAssertNotNil(PlexPersonDates.parse("1970-01-01"))
        XCTAssertNotNil(PlexPersonDates.parse("2020-02-29"))                 // bissextile
        XCTAssertNotNil(PlexPersonDates.parse("1970-01-01T00:00:00Z"))       // 10 premiers caractères
        for bad in ["2021-02-29", "1970-1-1", "19700101", "abcd-ef-gh", "", "1970/01/01", "1970-13-01", "1970-00-10", "0000-01-01"] {
            XCTAssertNil(PlexPersonDates.parse(bad), bad)
        }
        XCTAssertNil(PlexPersonDates.parse(nil))
    }

    func testAgeInUTCAroundBirthday() throws {
        let born = try XCTUnwrap(PlexPersonDates.parse("1990-03-01"))
        let dayBefore = try XCTUnwrap(PlexPersonDates.parse("2020-02-29"))
        let birthday = try XCTUnwrap(PlexPersonDates.parse("2020-03-01"))
        XCTAssertEqual(PlexPersonDates.age(born: born, at: dayBefore), 29)
        XCTAssertEqual(PlexPersonDates.age(born: born, at: birthday), 30)
        XCTAssertNil(PlexPersonDates.age(born: birthday, at: born))           // né après : incohérent
        XCTAssertNil(PlexPersonDates.age(born: try XCTUnwrap(PlexPersonDates.parse("1500-01-01")), at: birthday))
    }

    func testFormatDoesNotShiftToPreviousDayInQuebec() throws {
        let d = try XCTUnwrap(PlexPersonDates.parse("1970-01-01"))
        let text = PlexPersonDates.format(d)
        XCTAssertTrue(text.contains("1er janvier 1970") || text.contains("1 janvier 1970"), text)
        XCTAssertFalse(text.contains("31 décembre"))
    }

    func testLineForms() throws {
        let birth = try XCTUnwrap(PlexPersonDates.parse("1970-01-01"))
        let death = try XCTUnwrap(PlexPersonDates.parse("2020-01-01"))
        let now = try XCTUnwrap(PlexPersonDates.parse("2024-06-01"))
        XCTAssertTrue(PlexPersonDates.line(birthday: birth, deathday: nil, now: now)!.contains("54 ans"))
        XCTAssertTrue(PlexPersonDates.line(birthday: birth, deathday: death, now: now)!.contains("à 50 ans"))
        XCTAssertFalse(PlexPersonDates.line(birthday: nil, deathday: death, now: now)!.contains("ans"))
        XCTAssertNil(PlexPersonDates.line(birthday: nil, deathday: nil, now: now))
    }
}

final class PlexActorMappingTests: XCTestCase {
    private func dto(_ json: String) -> MediaContainerDTO {
        (try? JSONDecoder().decode(MediaContainerDTO.self, from: Data(json.utf8))) ?? MediaContainerDTO()
    }

    func testTagDTODecodesTagKey() throws {
        let tag = try JSONDecoder().decode(TagDTO.self, from: Data(#"{"id":1,"tag":"A","tagKey":"abc123"}"#.utf8))
        XCTAssertEqual(tag.tagKey, "abc123")
        let none = try JSONDecoder().decode(TagDTO.self, from: Data(#"{"id":1,"tag":"A"}"#.utf8))
        XCTAssertNil(none.tagKey)
    }

    func testCastKeepsRelativeAbsolutePlexAndRejectsOtherHosts() {
        let cast = PlexMapping.cast(dto("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","title":"F","Role":[
        {"id":1,"tag":"Rel","thumb":"/library/metadata/1/thumb/9","tagKey":"k1"},
        {"id":2,"tag":"Abs","thumb":"https://metadata-static.plex.tv/a/b.jpg","tagKey":"k2"},
        {"id":3,"tag":"Evil","thumb":"https://evil.com/p.jpg","tagKey":"k3"},
        {"id":4,"tag":"Http","thumb":"http://metadata-static.plex.tv/p.jpg"}]}]}}
        """))
        XCTAssertEqual(cast.count, 4)
        XCTAssertEqual(cast[0].thumbPath, "/library/metadata/1/thumb/9")
        XCTAssertNil(cast[0].remoteThumb)
        XCTAssertNil(cast[1].thumbPath)                                        // jamais passée au transcodeur
        XCTAssertEqual(cast[1].remoteThumb?.host, "metadata-static.plex.tv")
        XCTAssertNil(cast[2].remoteThumb)
        XCTAssertNil(cast[2].thumbPath)
        XCTAssertNil(cast[3].remoteThumb)
        XCTAssertEqual(cast.map(\.metadataKey), ["k1", "k2", "k3", nil])
    }

    func testSortedByYearDescending() {
        func item(_ k: String, _ y: Int?) -> PlexItem {
            PlexItem(ratingKey: k, type: .movie, title: k, year: y, thumbPath: nil, artPath: nil,
                     durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
        }
        let sorted = PlexProvider.sortedByYearDescending([item("a", nil), item("b", 1999), item("c", 2020), item("d", 1999)])
        XCTAssertEqual(sorted.map(\.ratingKey), ["c", "b", "d", "a"])
    }
}

@MainActor
final class PlexActorProfileViewModelTests: XCTestCase {
    private struct FakeProfiles: PlexPersonProfiling {
        let enabled: Bool
        let result: PlexPersonProfile?
        let counter: Counter
        var isEnabled: Bool { enabled }
        func profile(tagKey: String) async -> PlexPersonProfile? { counter.bump(); return result }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }
    private struct NoSource: PlexActorSource {
        func libraries() async throws -> [PlexLibrary] { [] }
        func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async throws -> [PlexItem] { [] }
        func imageURL(path: String, width: Int, height: Int) -> URL { URL(string: "https://x.test/")! }
    }

    private let person = PlexPerson(tagKey: "1", tag: "Ana", role: nil, thumbPath: nil, metadataKey: "abc123")

    func testDisabledMeansNoCallAndNoProfile() async {
        let c = Counter()
        let vm = PlexActorTitlesViewModel(person: person, source: NoSource())
        vm.attachProfiles(FakeProfiles(enabled: false, result: PlexPersonProfile(name: "X"), counter: c))
        await vm.loadProfile()
        XCTAssertNil(vm.profile)
        XCTAssertEqual(c.value, 0)
        XCTAssertNil(vm.datesLine())
    }

    func testEnabledLoadsProfileAndFailureIsSilent() async {
        let c = Counter()
        let vm = PlexActorTitlesViewModel(person: person, source: NoSource())
        vm.attachProfiles(FakeProfiles(enabled: true, result: nil, counter: c))
        await vm.loadProfile()
        XCTAssertNil(vm.profile)                       // échec = aucun message, aucune erreur
        XCTAssertFalse(vm.isLoadingProfile)
        XCTAssertEqual(vm.phase, .loading)             // la filmographie n'est pas touchée

        let vm2 = PlexActorTitlesViewModel(person: person, source: NoSource())
        vm2.attachProfiles(FakeProfiles(enabled: true, result: PlexPersonProfile(summary: "Bio"), counter: c))
        await vm2.loadProfile()
        XCTAssertEqual(vm2.profile?.summary, "Bio")
    }

    func testPersonWithoutMetadataKeyMakesNoCall() async {
        let c = Counter()
        let p = PlexPerson(tagKey: "1", tag: "Ana", role: nil, thumbPath: nil)
        let vm = PlexActorTitlesViewModel(person: p, source: NoSource())
        vm.attachProfiles(FakeProfiles(enabled: true, result: PlexPersonProfile(name: "X"), counter: c))
        await vm.loadProfile()
        XCTAssertEqual(c.value, 0)
    }

    func testEmptyFilmographyKeepsHeaderData() async {
        let vm = PlexActorTitlesViewModel(person: person, source: NoSource())
        vm.attachProfiles(FakeProfiles(enabled: true, result: PlexPersonProfile(summary: "Bio"), counter: Counter()))
        await vm.loadProfile()
        await vm.reload()
        XCTAssertEqual(vm.phase, .empty)
        XCTAssertEqual(vm.profile?.summary, "Bio")
    }
}
