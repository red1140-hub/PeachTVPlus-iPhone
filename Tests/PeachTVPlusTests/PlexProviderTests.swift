import XCTest
@testable import PeachTVPlus

/// `PlexProvider` avec une API factice (aucun réseau).
final class PlexProviderTests: XCTestCase {

    private func dto(_ json: String) -> MediaContainerDTO {
        (try? JSONDecoder().decode(MediaContainerDTO.self, from: Data(json.utf8))) ?? MediaContainerDTO()
    }

    private let server = PlexServer(id: "srv1", name: "Salon",
                                    address: URL(string: "https://192-168-1-5.abc123.plex.direct:32400")!,
                                    isLocal: true)

    private func makeProvider(_ api: FakePlexAPI) -> PlexProvider {
        PlexProvider(api: api, builder: PlexURLBuilder(server: server, token: "TKN"), token: "TKN")
    }

    func testHomeHubsMapsFromAPI() async throws {
        let api = FakePlexAPI()
        api.hubsResult = dto("""
        {"MediaContainer":{"Hub":[{"hubIdentifier":"home.continue","title":"Continuer","style":"hero",
        "Metadata":[{"ratingKey":"10","type":"movie","title":"Film A"}]}]}}
        """)
        let hubs = try await makeProvider(api).homeHubs()
        XCTAssertEqual(hubs.count, 1)
        XCTAssertEqual(hubs.first?.style, .hero)
        XCTAssertEqual(hubs.first?.items.first?.ratingKey, "10")
    }

    func testEmptyHubsGivesEmptyList() async throws {
        let hubs = try await makeProvider(FakePlexAPI()).homeHubs()
        XCTAssertTrue(hubs.isEmpty)
    }

    func testActorTitlesAggregatesAcrossLibraries() async throws {
        let api = FakePlexAPI()
        api.actorResults["1"] = dto("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"10","type":"movie","title":"A"},
        {"ratingKey":"11","type":"movie","title":"B"}]}}
        """)
        api.actorResults["2"] = dto("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"11","type":"movie","title":"B"},
        {"ratingKey":"20","type":"show","title":"C"}]}}
        """)
        let libs = [PlexLibrary(id: "1", title: "Films", type: .movie),
                    PlexLibrary(id: "2", title: "Séries", type: .show)]
        let person = PlexPerson(tagKey: "4001", tag: "Acteur", role: nil, thumbPath: nil)
        let items = try await makeProvider(api).actorTitles(person, across: libs)
        XCTAssertEqual(items.map(\.ratingKey), ["10", "11", "20"])           // fusionné, dédoublonné
        XCTAssertEqual(api.actorCalls.map { $0.sectionKey }.sorted(), ["1", "2"])  // 1 requête / bibliothèque (parallèle)
        XCTAssertEqual(api.actorCalls.map { $0.tagKey }, ["4001", "4001"])
    }

    func testActorTitlesSortedByYearDescendingNoYearLast() async throws {
        let api = FakePlexAPI()
        api.actorResults["1"] = dto("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"1","type":"movie","title":"Sans année"},
        {"ratingKey":"2","type":"movie","title":"Vieux","year":1999},
        {"ratingKey":"3","type":"movie","title":"Récent","year":2021}]}}
        """)
        api.actorResults["2"] = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"4","type":"show","title":"Milieu","year":2010},{"ratingKey":"2","type":"movie","title":"Doublon","year":1999}]}}"#)
        let libs = [PlexLibrary(id: "1", title: "Films", type: .movie),
                    PlexLibrary(id: "2", title: "Séries", type: .show)]
        let person = PlexPerson(tagKey: "4001", tag: "Acteur", role: nil, thumbPath: nil)
        let items = try await makeProvider(api).actorTitles(person, across: libs)
        XCTAssertEqual(items.map(\.ratingKey), ["3", "4", "2", "1"])
    }

    func testActorTitlesCappedPerLibrary() async throws {
        let api = FakePlexAPI()
        let many = (1...250).map { #"{"ratingKey":"\#($0)","type":"movie","title":"T\#($0)","year":2000}"# }.joined(separator: ",")
        api.actorResults["1"] = dto(#"{"MediaContainer":{"Metadata":[\#(many)]}}"#)
        let person = PlexPerson(tagKey: "4001", tag: "Acteur", role: nil, thumbPath: nil)
        let items = try await makeProvider(api).actorTitles(person, across: [PlexLibrary(id: "1", title: "F", type: .movie)])
        XCTAssertEqual(items.count, PlexProvider.actorTitlesPerLibraryCap)
    }

    func testSeriesCastReadsRolesFromMetadata() async throws {
        let api = FakePlexAPI()
        api.metadataResult = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"9","type":"show","title":"S","Role":[{"id":1,"tag":"Ana","filter":"actor=77","tagKey":"abc123"}]}]}}"#)
        let cast = try await makeProvider(api).seriesCast(ratingKey: "9")
        XCTAssertEqual(cast.map(\.tagKey), ["77"])
        XCTAssertEqual(cast.first?.metadataKey, "abc123")
    }

    func testActorTitlesSkipsFailingLibraryButSurfacesExpiredToken() async throws {
        let api = FakePlexAPI()
        api.actorErrors["1"] = PlexError.http(500)
        api.actorResults["2"] = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"20","type":"show","title":"C"}]}}"#)
        let libs = [PlexLibrary(id: "1", title: "Films", type: .movie),
                    PlexLibrary(id: "2", title: "Séries", type: .show)]
        let person = PlexPerson(tagKey: "4001", tag: "Acteur", role: nil, thumbPath: nil)
        let items = try await makeProvider(api).actorTitles(person, across: libs)
        XCTAssertEqual(items.map(\.ratingKey), ["20"])

        api.actorErrors["1"] = PlexError.tokenExpired
        do {
            _ = try await makeProvider(api).actorTitles(person, across: libs)
            XCTFail("le jeton expiré doit remonter")
        } catch {
            XCTAssertEqual(error as? PlexError, .tokenExpired)
        }
    }

    func testSearchSplitsMoviesAndShows() async throws {
        let api = FakePlexAPI()
        api.searchResult = dto("""
        {"MediaContainer":{"Hub":[
        {"hubIdentifier":"movie","title":"Films","Metadata":[{"ratingKey":"10","type":"movie","title":"Film"}]},
        {"hubIdentifier":"show","title":"Séries","Metadata":[{"ratingKey":"20","type":"show","title":"Série"},
        {"ratingKey":"10","type":"movie","title":"Film"}]},
        {"hubIdentifier":"episode","title":"Épisodes","Metadata":[{"ratingKey":"30","type":"episode","title":"Ép"}]}
        ]}}
        """)
        let result = try await makeProvider(api).search("x")
        XCTAssertEqual(result.movies.map(\.ratingKey), ["10"])
        XCTAssertEqual(result.shows.map(\.ratingKey), ["20"])
    }

    func testStreamURLNilWhenNoPart() async throws {
        let api = FakePlexAPI()
        api.metadataResult = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"10","type":"movie","title":"A"}]}}"#)
        let item = PlexItem(ratingKey: "10", type: .movie, title: "A", year: nil, thumbPath: nil, artPath: nil,
                            durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
        let provider = makeProvider(api)
        let stream = try await provider.streamURL(for: item)
        let download = try await provider.downloadPartURL(for: item)
        XCTAssertNil(stream)
        XCTAssertNil(download)
    }

    func testStreamURLBuiltFromFirstPart() async throws {
        let api = FakePlexAPI()
        api.metadataResult = dto("""
        {"MediaContainer":{"Metadata":[{"ratingKey":"10","type":"movie","title":"A",
        "Media":[{"container":"mkv","Part":[{"key":"/library/parts/42/file.mkv"}]}]}]}}
        """)
        let item = PlexItem(ratingKey: "10", type: .movie, title: "A", year: nil, thumbPath: nil, artPath: nil,
                            durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
        let provider = makeProvider(api)
        let url = try await provider.streamURL(for: item)
        XCTAssertEqual(url?.path, "/library/parts/42/file.mkv")
        let part = try await provider.mediaPart(for: item)
        XCTAssertEqual(part?.container, "mkv")
        // Après résolution, le contrat synchrone `MediaProvider` renvoie la même URL.
        XCTAssertEqual(provider.resolveStreamURL(MediaItem(id: "10", title: "A"))?.path, "/library/parts/42/file.mkv")
    }

    func testSeriesDetailAndEpisodesUseChildren() async throws {
        let api = FakePlexAPI()
        api.metadataResult = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"20","type":"show","title":"S"}]}}"#)
        api.childrenResults["20"] = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"21","type":"season","title":"Saison 1","index":1}]}}"#)
        api.childrenResults["21"] = dto(#"{"MediaContainer":{"Metadata":[{"ratingKey":"22","type":"episode","title":"É1","index":1}]}}"#)
        let provider = makeProvider(api)
        let detail = try await provider.seriesDetail(ratingKey: "20")
        XCTAssertEqual(detail?.seasons.map(\.ratingKey), ["21"])
        let eps = try await provider.episodes(seasonRatingKey: "21")
        XCTAssertEqual(eps.map(\.ratingKey), ["22"])
    }

    func testTokenExpiredPropagatesFromHubs() async {
        let api = FakePlexAPI()
        api.hubsError = PlexError.tokenExpired
        do {
            _ = try await makeProvider(api).homeHubs()
            XCTFail("doit lever")
        } catch {
            XCTAssertEqual(error as? PlexError, .tokenExpired)
        }
    }
}

/// API factice : renvoie des conteneurs préparés, enregistre les appels.
final class FakePlexAPI: PlexAPIProtocol, @unchecked Sendable {
    var hubsResult = MediaContainerDTO()
    var hubsError: Error?
    var searchResult = MediaContainerDTO()
    var metadataResult = MediaContainerDTO()
    var childrenResults: [String: MediaContainerDTO] = [:]
    var actorResults: [String: MediaContainerDTO] = [:]
    var actorErrors: [String: Error] = [:]
    private let callsLock = NSLock()
    private var _actorCalls: [(sectionKey: String, tagKey: String)] = []
    /// Lecture/écriture verrouillées : `actorTitles` interroge les bibliothèques en parallèle.
    var actorCalls: [(sectionKey: String, tagKey: String)] {
        callsLock.lock(); defer { callsLock.unlock() }
        return _actorCalls
    }
    private func recordActorCall(_ call: (sectionKey: String, tagKey: String)) {
        callsLock.lock(); defer { callsLock.unlock() }
        _actorCalls.append(call)
    }
    var timelineCalls: [(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int)] = []

    func hubs() async throws -> MediaContainerDTO {
        if let hubsError { throw hubsError }
        return hubsResult
    }
    func librarySections() async throws -> MediaContainerDTO { MediaContainerDTO() }
    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool) async throws -> MediaContainerDTO {
        MediaContainerDTO()
    }
    func metadata(ratingKey: String) async throws -> MediaContainerDTO { metadataResult }
    func children(ratingKey: String) async throws -> MediaContainerDTO {
        childrenResults[ratingKey] ?? MediaContainerDTO()
    }
    func search(_ q: String) async throws -> MediaContainerDTO { searchResult }
    func actorTitles(sectionKey: String, tagKey: String) async throws -> MediaContainerDTO {
        recordActorCall((sectionKey, tagKey))
        if let error = actorErrors[sectionKey] { throw error }
        return actorResults[sectionKey] ?? MediaContainerDTO()
    }
    func ping() async -> Bool { true }
    func postTimeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) async {
        timelineCalls.append((ratingKey, timeMs, state, durationMs))
    }
}
