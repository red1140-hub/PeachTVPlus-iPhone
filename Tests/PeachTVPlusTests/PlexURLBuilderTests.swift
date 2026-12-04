import XCTest
@testable import PeachTVPlus

/// Fabrique d'URLs Plex + masquage/réinjection du jeton (jamais de jeton dans une URL persistée).
final class PlexURLBuilderTests: XCTestCase {

    private let server = PlexServer(id: "srv1", name: "Salon",
                                    address: URL(string: "https://192-168-1-5.abc123.plex.direct:32400")!,
                                    isLocal: true)
    private var builder: PlexURLBuilder { PlexURLBuilder(server: server, token: "TKN") }

    private func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    func testHubsURLCarriesToken() {
        let url = builder.hubs()
        XCTAssertEqual(url.path, "/hubs")
        XCTAssertEqual(queryItems(url)["X-Plex-Token"], "TKN")
    }

    func testEveryEndpointCarriesToken() {
        let urls = [
            builder.hubs(), builder.librarySections(),
            builder.items(sectionKey: "1", sort: .titleAsc, unwatchedOnly: true),
            builder.metadata(ratingKey: "10"), builder.children(ratingKey: "10"),
            builder.search("x"), builder.actorTitles(sectionKey: "1", tagKey: "4001"),
            builder.image(path: "/library/metadata/10/thumb/1", width: 300, height: 450),
            builder.downloadPart(partKey: "/library/parts/42/file.mkv"),
            builder.timeline(ratingKey: "10", timeMs: 1000, state: .playing, durationMs: 5000),
        ]
        for url in urls {
            XCTAssertEqual(queryItems(url)["X-Plex-Token"], "TKN")
        }
    }

    func testItemsURLCarriesSortAndUnwatchedFilter() {
        let url = builder.items(sectionKey: "1", sort: .addedAt, unwatchedOnly: true)
        XCTAssertEqual(url.path, "/library/sections/1/all")
        XCTAssertEqual(queryItems(url)["sort"], "addedAt:desc")
        XCTAssertEqual(queryItems(url)["unwatched"], "1")

        let plain = builder.items(sectionKey: "1", sort: nil, unwatchedOnly: false)
        XCTAssertNil(queryItems(plain)["sort"])
        XCTAssertNil(queryItems(plain)["unwatched"])
    }

    func testItemsURLCarriesPaginationParameters() {
        let url = builder.items(sectionKey: "1", sort: .titleAsc, unwatchedOnly: false, offset: 120, limit: 60)
        XCTAssertEqual(queryItems(url)["X-Plex-Container-Start"], "120")
        XCTAssertEqual(queryItems(url)["X-Plex-Container-Size"], "60")
        XCTAssertEqual(queryItems(url)["X-Plex-Token"], "TKN")

        let plain = builder.items(sectionKey: "1", sort: nil, unwatchedOnly: false)
        XCTAssertNil(queryItems(plain)["X-Plex-Container-Start"])
        XCTAssertNil(queryItems(plain)["X-Plex-Container-Size"])
    }

    func testMetadataAndChildrenPaths() {
        XCTAssertEqual(builder.metadata(ratingKey: "10").path, "/library/metadata/10")
        XCTAssertEqual(builder.children(ratingKey: "10").path, "/library/metadata/10/children")
    }

    func testImageURLUsesTranscodePhoto() {
        let url = builder.image(path: "/library/metadata/10/thumb/1700", width: 300, height: 450)
        XCTAssertEqual(url.path, "/photo/:/transcode")
        let q = queryItems(url)
        XCTAssertEqual(q["width"], "300")
        XCTAssertEqual(q["height"], "450")
        XCTAssertEqual(q["url"], "/library/metadata/10/thumb/1700")
    }

    func testActorFilterUsesSectionTagKey() {
        let url = builder.actorTitles(sectionKey: "2", tagKey: "4001")
        XCTAssertEqual(url.path, "/library/sections/2/all")
        XCTAssertEqual(queryItems(url)["actor"], "4001")
    }

    func testSearchEncodesSpecialCharacters() {
        let url = builder.search("Tom & Jerry+")
        XCTAssertEqual(queryItems(url)["query"], "Tom & Jerry+")        // « & » et « + » bien échappés
        XCTAssertEqual(queryItems(url)["X-Plex-Token"], "TKN")          // pas d'injection de paramètre
    }

    func testSectionKeyCannotEscapePath() {
        let url = builder.items(sectionKey: "1/../../x", sort: nil, unwatchedOnly: false)
        XCTAssertEqual(url.host, server.address.host)
        // Les « / » de la clé sont encodés (%2F) : un seul segment, aucune remontée de chemin.
        XCTAssertTrue(url.absoluteString.contains("/library/sections/1%2F..%2F..%2Fx/all"))
        XCTAssertFalse(url.absoluteString.contains("/../"))
    }

    func testTimelineURLParameters() {
        let url = builder.timeline(ratingKey: "10", timeMs: 12_000, state: .paused, durationMs: 90_000)
        XCTAssertEqual(url.path, "/:/timeline")
        let q = queryItems(url)
        XCTAssertEqual(q["state"], "paused")
        XCTAssertEqual(q["time"], "12000")
        XCTAssertEqual(q["duration"], "90000")
        XCTAssertEqual(q["ratingKey"], "10")
    }

    func testMaskRemovesTokenAndReinjectRestoresIt() { // Review Focus #5
        let u = builder.downloadPart(partKey: "/library/parts/42/file.mkv")
        XCTAssertTrue(u.absoluteString.contains("X-Plex-Token=TKN"))   // l'URL éphémère porte le jeton
        let masked = PlexURLBuilder.mask(u)
        XCTAssertFalse(masked.contains("X-Plex-Token"))
        XCTAssertFalse(masked.contains("TKN"))
        XCTAssertTrue(masked.contains("/library/parts/42/file.mkv"))   // le reste est conservé
        XCTAssertEqual(PlexURLBuilder.reinject(masked, token: "TKN")?.query?.contains("X-Plex-Token=TKN"), true)
    }

    func testMaskKeepsOtherQueryParametersAndIsIdempotent() {
        let u = builder.downloadPart(partKey: "/library/parts/42/file.mkv")
        let masked = PlexURLBuilder.mask(u)
        XCTAssertTrue(masked.contains("download=1"))
        XCTAssertEqual(PlexURLBuilder.mask(URL(string: masked)!), masked)
    }

    func testReinjectReplacesAnyStaleTokenAndRejectsEmptyToken() { // Review Focus #5
        let stale = "https://h.example:32400/library/parts/1/f.mp4?download=1&X-Plex-Token=OLD"
        let url = PlexURLBuilder.reinject(stale, token: "NEW")
        XCTAssertEqual(url?.query?.contains("X-Plex-Token=NEW"), true)
        XCTAssertEqual(url?.query?.contains("OLD"), false)
        XCTAssertNil(PlexURLBuilder.reinject(stale, token: ""))
    }

    func testReinjectRejectsNonHTTPSchemes() {
        XCTAssertNil(PlexURLBuilder.reinject("file:///etc/passwd", token: "T"))
        XCTAssertNil(PlexURLBuilder.reinject("javascript:alert(1)", token: "T"))
        XCTAssertNil(PlexURLBuilder.reinject("pas une url", token: "T"))
    }

    func testBuilderDescriptionNeverLeaksToken() {
        XCTAssertFalse("\(builder)".contains("TKN"))
    }

    func testRemoteServerUsesPlexDirectHostFromServerAddress() { // Review Focus #1
        // L'URL part de server.address telle quelle (plex.direct = cert valide) ; aucun TrustAll requis.
        let url = builder.hubs()
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "192-168-1-5.abc123.plex.direct")
        XCTAssertEqual(url.port, 32400)
    }

    func testPlainHTTPServerKeepsItsSchemeWithoutUpgradeOrDowngrade() { // Review Focus #1
        let http = PlexServer(id: "s2", name: "Local", address: URL(string: "http://192.168.1.9:32400")!, isLocal: true)
        let url = PlexURLBuilder(server: http, token: "T").hubs()
        XCTAssertEqual(url.scheme, "http")       // le consentement HTTP se décide en amont (Task 10)
        XCTAssertEqual(url.host, "192.168.1.9")
    }

    func testServerAddressWithPathPrefixAndCredentialsIsSanitized() {
        let s = PlexServer(id: "s3", name: "Proxy",
                           address: URL(string: "https://user:pw@h.example/plex/")!, isLocal: false)
        let url = PlexURLBuilder(server: s, token: "T").hubs()
        XCTAssertEqual(url.path, "/plex/hubs")
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)
    }
}
