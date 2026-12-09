import XCTest
@testable import PeachTVPlus

/// URLProtocol factice avec redirections (le `MockURLProtocol` partagé n'en gère pas).
final class M3uStubProtocol: URLProtocol {
    enum Route {
        case ok(Data, status: Int)
        case redirect(to: String)
        case fail(URLError.Code)
    }
    nonisolated(unsafe) static var routes: [String: Route] = [:]
    nonisolated(unsafe) static var requested: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        M3uStubProtocol.requested.append(url.absoluteString)
        switch M3uStubProtocol.routes[url.absoluteString] {
        case .ok(let data, let status):
            let r = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let r = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                    headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: r)
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case nil:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        }
    }
    override func stopLoading() {}
}

final class M3uClientTests: XCTestCase {

    private var defaults: UserDefaults!
    private var consent: CleartextConsent!
    private let playlist = "#EXTM3U\n#EXTINF:-1 group-title=\"G\",A\nhttps://s.com/1\n"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "m3u.test.\(UUID().uuidString)")
        consent = CleartextConsent(defaults: defaults)
        M3uStubProtocol.routes = [:]
        M3uStubProtocol.requested = []
    }

    private func client(maxBytes: Int = M3uClient.maxBytes) -> M3uClient {
        M3uClient(consent: consent, maxBytes: maxBytes, protocolClasses: [M3uStubProtocol.self])
    }

    private func assertThrows(_ expected: M3uError, link: String, client: M3uClient? = nil,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await (client ?? self.client()).fetch(link: link)
            XCTFail("aucune erreur levée", file: file, line: line)
        } catch let error as M3uError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("erreur inattendue (non M3uError)", file: file, line: line)
        }
    }

    func testSuccess200ParsesEntries() async throws {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .ok(Data(playlist.utf8), status: 200)
        let entries = try await client().fetch(link: "https://ex.com/a.m3u")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].group, "G")
    }

    func testHttp404MapsToHttpError() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .ok(Data(), status: 404)
        await assertThrows(.http(404), link: "https://ex.com/a.m3u")
    }

    func testEmptyOrInvalidPlaylistThrowsEmptyPlaylist() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .ok(Data("<html>nope</html>".utf8), status: 200)
        await assertThrows(.emptyPlaylist, link: "https://ex.com/a.m3u")
    }

    func testTooLargeBodyIsRejected() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .ok(Data(repeating: 65, count: 2_000), status: 200)
        await assertThrows(.tooLarge, link: "https://ex.com/a.m3u", client: client(maxBytes: 1_000))
    }

    func testNetworkFailureIsMappedWithoutLeakingTheUrl() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u?token=SECRET"] = .fail(.notConnectedToInternet)
        await assertThrows(.network, link: "https://ex.com/a.m3u?token=SECRET")
    }

    func testTimeoutIsMapped() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .fail(.timedOut)
        await assertThrows(.timeout, link: "https://ex.com/a.m3u")
    }

    func testNonHttpSchemeRefusedBeforeAnyRequest() async {
        await assertThrows(.schemeNotAllowed, link: "file:///etc/passwd")
        await assertThrows(.schemeNotAllowed, link: "ftp://ex.com/a.m3u")
        XCTAssertTrue(M3uStubProtocol.requested.isEmpty)
    }

    func testHttpWithoutConsentIsRefusedBeforeAnyRequest() async {
        await assertThrows(.cleartextNotConsented, link: "http://ex.com/a.m3u")
        XCTAssertTrue(M3uStubProtocol.requested.isEmpty)
    }

    func testHttpWithConsentIsFetched() async throws {
        consent.grant(host: "ex.com")
        M3uStubProtocol.routes["http://ex.com/a.m3u"] = .ok(Data(playlist.utf8), status: 200)
        let entries = try await client().fetch(link: "http://ex.com/a.m3u")
        XCTAssertEqual(entries.count, 1)
    }

    func testHttpsToHttpRedirectIsRefused() async {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .redirect(to: "http://cdn.com/a.m3u")
        M3uStubProtocol.routes["http://cdn.com/a.m3u"] = .ok(Data(playlist.utf8), status: 200)
        consent.grant(host: "cdn.com")      // même avec consentement : https → http reste interdit
        await assertThrows(.network, link: "https://ex.com/a.m3u")
        XCTAssertFalse(M3uStubProtocol.requested.contains("http://cdn.com/a.m3u"))
    }

    func testHttpsToOtherHttpsHostRedirectIsFollowed() async throws {
        M3uStubProtocol.routes["https://ex.com/a.m3u"] = .redirect(to: "https://cdn.com/a.m3u")
        M3uStubProtocol.routes["https://cdn.com/a.m3u"] = .ok(Data(playlist.utf8), status: 200)
        let entries = try await client().fetch(link: "https://ex.com/a.m3u")
        XCTAssertEqual(entries.count, 1)
    }

    // MARK: Politique de redirection (pure)

    func testRedirectPolicy() {
        let https = URL(string: "https://a.com/x")!
        let http = URL(string: "http://a.com/x")!
        let otherHttp = URL(string: "http://b.com/x")!
        let otherHttps = URL(string: "https://b.com/x")!
        let file = URL(string: "file:///etc/passwd")!
        let consented: (String) -> Bool = { $0 == "b.com" }
        let none: (String) -> Bool = { _ in false }

        XCTAssertFalse(M3uRedirectPolicy.allows(from: https, to: http, consent: { _ in true }))   // downgrade
        XCTAssertTrue(M3uRedirectPolicy.allows(from: https, to: otherHttps, consent: none))       // CDN
        XCTAssertTrue(M3uRedirectPolicy.allows(from: http, to: https, consent: none))             // upgrade
        XCTAssertFalse(M3uRedirectPolicy.allows(from: http, to: otherHttp, consent: none))
        XCTAssertTrue(M3uRedirectPolicy.allows(from: http, to: otherHttp, consent: consented))
        XCTAssertFalse(M3uRedirectPolicy.allows(from: https, to: file, consent: { _ in true }))
    }

    func testErrorMessagesNeverContainALink() {
        let all: [M3uError] = [.invalidLink, .schemeNotAllowed, .cleartextNotConsented, .http(404),
                               .network, .tooLarge, .timeout, .emptyPlaylist, .channelNotFound]
        for e in all {
            XCTAssertFalse(e.frenchMessage.contains("://") && !e.frenchMessage.contains("http:// ou https://"))
            XCTAssertFalse("\(e)".contains("://"))
        }
    }
}
