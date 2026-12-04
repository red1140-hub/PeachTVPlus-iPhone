import XCTest
@testable import PeachTVPlus

/// Décodage tolérant + mapping des DTOs Plex vers les modèles.
final class PlexMappingTests: XCTestCase {

    private func decode(_ data: Data) throws -> MediaContainerDTO {
        try JSONDecoder().decode(MediaContainerDTO.self, from: data)
    }

    func testDecodeHubsFromSampleJSON() throws {
        let hubs = PlexMapping.hubs(try decode(Fixtures.plexHubs))
        XCTAssertEqual(hubs.first?.title, "Continuer à regarder")
        XCTAssertEqual(hubs.first?.style, .hero)
        XCTAssertEqual(hubs.first?.items.first?.viewOffsetMs, 2_880_000)
        XCTAssertEqual(hubs.first?.items.first?.durationMs, 7_200_000)
        XCTAssertEqual(hubs.first?.items.first?.year, 2019)
        XCTAssertEqual(hubs.first?.items.first?.thumbPath, "/library/metadata/101/thumb/1700")
    }

    func testHubWithoutItemsAndOutOfScopeTypesAreDropped() throws {
        let hubs = PlexMapping.hubs(try decode(Fixtures.plexHubs))
        XCTAssertEqual(hubs.map(\.id), ["home.continue", "movie.recentlyadded"])  // « Hub vide » écarté
        // « clip » (hors périmètre) et la chaîne « pas un objet » ne ressortent pas.
        XCTAssertEqual(hubs.last?.items.map(\.ratingKey), ["102"])
        XCTAssertEqual(hubs.last?.style, .poster)
    }

    func testNumericRatingKeyAndStringYearAreAccepted() throws {
        let item = try XCTUnwrap(PlexMapping.hubs(try decode(Fixtures.plexHubs)).last?.items.first)
        XCTAssertEqual(item.ratingKey, "102")      // ratingKey numérique
        XCTAssertEqual(item.year, 2020)            // année en chaîne
    }

    func testWatchedFlagFromViewCount() throws {
        let hubs = PlexMapping.hubs(try decode(Fixtures.plexHubs))
        XCTAssertFalse(try XCTUnwrap(hubs.first?.items.first).isWatched)   // viewCount absent
        XCTAssertTrue(try XCTUnwrap(hubs.last?.items.first).isWatched)     // viewCount = 1
    }

    func testEmptyMediaContainerMapsToEmptyArrays() throws { // Review Focus #2
        let dto = try decode(Fixtures.plexEmpty)
        XCTAssertTrue(PlexMapping.hubs(dto).isEmpty)
        XCTAssertTrue(PlexMapping.items(dto).isEmpty)
        XCTAssertTrue(PlexMapping.libraries(dto).isEmpty)
        XCTAssertTrue(PlexMapping.seasons(dto).isEmpty)
        XCTAssertTrue(PlexMapping.episodes(dto).isEmpty)
        XCTAssertTrue(PlexMapping.cast(dto).isEmpty)
        XCTAssertNil(PlexMapping.firstPart(dto))
    }

    func testMissingMediaContainerKeyDoesNotThrow() throws { // Review Focus #2
        let dto = try decode(Data("{}".utf8))
        XCTAssertTrue(PlexMapping.hubs(dto).isEmpty)
        XCTAssertTrue(PlexMapping.items(dto).isEmpty)
    }

    func testTolerantDecodeSkipsMalformedItem() throws {
        let json = """
        {"MediaContainer":{"Metadata":[
          {"type":"movie","title":"Sans ratingKey"},
          {"ratingKey":"7","type":"movie","title":"Valide"},
          {"ratingKey":"8","type":"movie"},
          42
        ]}}
        """
        let items = PlexMapping.items(try decode(Data(json.utf8)))
        XCTAssertEqual(items.map(\.ratingKey), ["7"])   // pas de throw, seuls les valides restent
    }

    func testThumbAbsoluteURLFromHostileServerIsRejected() throws {
        let json = """
        {"MediaContainer":{"Metadata":[
          {"ratingKey":"1","type":"movie","title":"A","thumb":"http://evil.example/x.jpg","art":"//evil.example/y"}
        ]}}
        """
        let item = try XCTUnwrap(PlexMapping.items(try decode(Data(json.utf8))).first)
        XCTAssertNil(item.thumbPath)
        XCTAssertNil(item.artPath)
    }

    func testLibrariesKeepOnlyMovieAndShow() throws {
        let libs = PlexMapping.libraries(try decode(Fixtures.plexSections))
        XCTAssertEqual(libs, [PlexLibrary(id: "1", title: "Films", type: .movie),
                              PlexLibrary(id: "2", title: "Séries", type: .show)])
    }

    func testCastUsesActorFilterOrTagId() throws {
        let cast = PlexMapping.cast(try decode(Fixtures.plexMovieMetadata))
        XCTAssertEqual(cast.map(\.tagKey), ["4001", "4002"])     // « Sans identifiant » écarté
        XCTAssertEqual(cast.first?.tag, "Alice Martin")
        XCTAssertEqual(cast.first?.role, "Claire")
    }

    func testFirstPartExposesKeyAndContainer() throws {
        let part = PlexMapping.firstPart(try decode(Fixtures.plexMovieMetadata))
        XCTAssertEqual(part, PlexMediaPart(key: "/library/parts/42/1700/file.mkv", container: "mkv"))
    }

    func testSeasonsAndEpisodes() throws {
        let seasons = PlexMapping.seasons(try decode(Fixtures.plexSeasons))
        XCTAssertEqual(seasons.map(\.index), [1, 2])
        XCTAssertEqual(seasons.map(\.episodeCount), [8, 10])

        let episodes = PlexMapping.episodes(try decode(Fixtures.plexEpisodes))
        XCTAssertEqual(episodes.first?.title, "Pilote")
        XCTAssertEqual(episodes.first?.viewOffsetMs, 600_000)
    }

    func testServersFromResourcesPicksLocalDirectConnection() throws {
        let dto = try JSONDecoder().decode(ResourcesDTO.self, from: Fixtures.plexResources)
        let servers = PlexMapping.servers(dto)
        XCTAssertEqual(servers.count, 1)                          // le « client » est ignoré
        XCTAssertEqual(servers.first?.id, "abc123")
        XCTAssertEqual(servers.first?.isLocal, true)
        XCTAssertEqual(servers.first?.address.host, "192-168-1-5.abc123.plex.direct")
    }
}
