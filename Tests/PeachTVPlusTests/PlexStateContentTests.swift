import XCTest
@testable import PeachTVPlus

/// Mapping pur phase → contenu affichable des états Plex (la vue elle-même n'est pas testée).
final class PlexStateContentTests: XCTestCase {

    func testLoadingAndLoadedProduceNoStateContent() {
        XCTAssertNil(PlexStateContent.make(phase: .loading, context: .home))
        XCTAssertNil(PlexStateContent.make(phase: .loaded, context: .home))
    }

    func testTokenExpiredIsDistinctFromGenericErrorInEveryContext() {
        let contexts: [PlexStateContext] = [.home, .library(unwatchedOnly: false), .actorTitles,
                                            .movieDetail, .seriesSeasons, .seriesEpisodes, .serverLibraries]
        for context in contexts {
            let expired = PlexStateContent.make(phase: .tokenExpired, context: context)
            let generic = PlexStateContent.make(phase: .error("boom"), context: context)
            XCTAssertEqual(expired?.action, .reconnect)
            XCTAssertEqual(expired?.tone, .tokenExpired)
            XCTAssertEqual(generic?.action, .retry)
            XCTAssertEqual(generic?.tone, .error)
            XCTAssertNotEqual(expired?.title, generic?.title)
            XCTAssertNotEqual(expired?.icon, generic?.icon)
        }
    }

    func testErrorKeepsServerMessageAsDetail() {
        let content = PlexStateContent.make(phase: .error("Connexion au serveur Plex impossible (x)."),
                                            context: .library(unwatchedOnly: false))
        XCTAssertEqual(content?.detail, "Connexion au serveur Plex impossible (x).")
    }

    func testEmptyErrorMessageFallsBackToNonEmptyDetail() {
        let content = PlexStateContent.make(phase: .error(""), context: .home)
        XCTAssertFalse(content?.detail.isEmpty ?? true)
    }

    func testHomeNoServerOffersAddServer() {
        XCTAssertEqual(PlexStateContent.make(phase: .noServer, context: .home)?.action, .addServer)
    }

    func testNoServerElsewhereHasNoAction() {
        XCTAssertEqual(PlexStateContent.make(phase: .noServer, context: .library(unwatchedOnly: false))?.action, PlexStateAction.noAction)
        XCTAssertEqual(PlexStateContent.make(phase: .noServer, context: .actorTitles)?.action, PlexStateAction.noAction)
        XCTAssertEqual(PlexStateContent.make(phase: .noServer, context: .movieDetail)?.action, PlexStateAction.noAction)
    }

    func testLibraryEmptyRetryOnlyWhenNotFiltered() {
        XCTAssertEqual(PlexStateContent.make(phase: .empty, context: .library(unwatchedOnly: false))?.action, .retry)
        XCTAssertEqual(PlexStateContent.make(phase: .empty, context: .library(unwatchedOnly: true))?.action, PlexStateAction.noAction)
        XCTAssertNotEqual(PlexStateContent.make(phase: .empty, context: .library(unwatchedOnly: true))?.detail,
                          PlexStateContent.make(phase: .empty, context: .library(unwatchedOnly: false))?.detail)
    }

    func testHomeEmptyOffersRetryAndOthersAreNeutral() {
        let home = PlexStateContent.make(phase: .empty, context: .home)
        XCTAssertEqual(home?.action, .retry)
        XCTAssertEqual(home?.tone, .neutral)
        XCTAssertEqual(PlexStateContent.make(phase: .empty, context: .seriesEpisodes)?.action, PlexStateAction.noAction)
    }

    func testLibrariesPhaseBridge() {
        XCTAssertEqual(PlexLibrariesPhase.idle.asLoadPhase, .loading)
        XCTAssertEqual(PlexLibrariesPhase.loading.asLoadPhase, .loading)
        XCTAssertEqual(PlexLibrariesPhase.loaded.asLoadPhase, .loaded)
        XCTAssertEqual(PlexLibrariesPhase.empty.asLoadPhase, .empty)
        XCTAssertEqual(PlexLibrariesPhase.tokenExpired.asLoadPhase, .tokenExpired)
        XCTAssertEqual(PlexLibrariesPhase.error("x").asLoadPhase, .error("x"))
    }
}
