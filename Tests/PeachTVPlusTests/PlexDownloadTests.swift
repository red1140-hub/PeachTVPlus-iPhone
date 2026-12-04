import XCTest
@testable import PeachTVPlus

/// Résolution de téléchargement source-neutre : Xtream (non-régression) + Plex (Review Focus #5).
final class PlexDownloadTests: XCTestCase {

    private let creds = XtreamCredentials(serverUrl: "http://s.com", username: "bob", password: "pw123")
    private let server = PlexServer(id: "srv1", name: "Salon",
                                    address: URL(string: "https://192-168-1-5.abc123.plex.direct:32400")!,
                                    isLocal: true)

    private func record(masked: String, playlistId: String) -> DownloadRecord {
        DownloadRecord(contentKey: "movie:1", contentType: ContentType.vod.rawValue, playlistId: playlistId,
                       title: "T", maskedURL: masked, ext: "mp4", localPath: nil,
                       status: DownloadStatus.queued.rawValue, percent: 0, bytesDownloaded: 0,
                       totalBytes: nil, resumeData: nil, errorMessage: nil, updatedAt: 0)
    }

    private var plexMasked: String {
        PlexDownloadSource.maskedURL(for:
            PlexURLBuilder(server: server, token: "TKN").downloadPart(partKey: "/library/parts/42/file.mkv"))
    }

    // MARK: Xtream (non-régression)

    func testXtreamResolutionUnchanged() {
        let masked = XtreamURLFactory(credentials: creds).maskedStreamURLString(kind: .movie, id: "7", ext: "mp4")
        let rec = record(masked: masked, playlistId: "pl1")
        let src = XtreamDownloadSource { _ in self.creds }
        XCTAssertEqual(src.resolve(rec), XtreamURLFactory.reinjectCredentials(into: masked, credentials: creds))
        XCTAssertEqual(src.resolve(rec)?.absoluteString, "http://s.com/movie/bob/pw123/7.mp4")
    }

    func testXtreamHostGuardStillRejectsOtherHost() {
        let masked = XtreamURLFactory(credentials: creds).maskedStreamURLString(kind: .movie, id: "7", ext: "mp4")
        let other = XtreamCredentials(serverUrl: "http://other.com", username: "bob", password: "pw123")
        XCTAssertNil(XtreamDownloadSource { _ in other }.resolve(record(masked: masked, playlistId: "pl1")))
    }

    func testXtreamNilWithoutCredentials() {
        let masked = XtreamURLFactory(credentials: creds).maskedStreamURLString(kind: .movie, id: "7", ext: "mp4")
        XCTAssertNil(XtreamDownloadSource { _ in nil }.resolve(record(masked: masked, playlistId: "pl1")))
    }

    // MARK: Plex

    func testPlexMaskedURLHasNoToken() {
        XCTAssertFalse(plexMasked.contains("TKN"))
        XCTAssertFalse(plexMasked.contains("X-Plex-Token"))
        XCTAssertTrue(plexMasked.contains("download=1"))
    }

    func testPlexResolveReinjectsToken() {
        let rec = record(masked: plexMasked, playlistId: "plex:srv1")
        let url = PlexDownloadSource.resolve(record: rec, token: "TKN", server: server)
        let items = URLComponents(url: url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "X-Plex-Token" }?.value, "TKN")
        XCTAssertEqual(url?.path, "/library/parts/42/file.mkv")
    }

    func testPlexMaskThenResolveRestoresOriginalURL() {
        let original = PlexURLBuilder(server: server, token: "TKN").downloadPart(partKey: "/library/parts/42/file.mkv")
        let rec = record(masked: PlexDownloadSource.maskedURL(for: original), playlistId: "plex:srv1")
        XCTAssertEqual(PlexDownloadSource.resolve(record: rec, token: "TKN", server: server)?.absoluteString,
                       original.absoluteString)
    }

    func testPlexResolveNilWithoutToken() {
        let rec = record(masked: plexMasked, playlistId: "plex:srv1")
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: nil, server: server))
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: "", server: server))
    }

    func testPlexHostGuardRejectsOtherHostPortOrScheme() {
        let rec = record(masked: plexMasked, playlistId: "plex:srv1")
        let otherHost = PlexServer(id: "srv1", name: "X", address: URL(string: "https://evil.example.com:32400")!, isLocal: false)
        let otherPort = PlexServer(id: "srv1", name: "X",
                                   address: URL(string: "https://192-168-1-5.abc123.plex.direct:9999")!, isLocal: false)
        let downgraded = PlexServer(id: "srv1", name: "X",
                                    address: URL(string: "http://192-168-1-5.abc123.plex.direct:32400")!, isLocal: false)
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: "TKN", server: otherHost))
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: "TKN", server: otherPort))
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: "TKN", server: downgraded))
    }

    func testPlexResolveRejectsNonHttpScheme() {
        let rec = record(masked: "file:///etc/passwd", playlistId: "plex:srv1")
        XCTAssertNil(PlexDownloadSource.resolve(record: rec, token: "TKN"))
    }

    func testPlaylistIdRoundTrip() {
        let pid = PlexDownloadSource.playlistId(serverId: "srv1")
        XCTAssertEqual(pid, "plex:srv1")
        XCTAssertEqual(PlexDownloadSource.serverId(from: pid), "srv1")
        XCTAssertNil(PlexDownloadSource.serverId(from: "plex:"))
        XCTAssertNil(PlexDownloadSource.serverId(from: "pl1"))
    }

    func testOnlyDirectPlayIsDownloadable() {
        XCTAssertTrue(PlexDownloadSource.isDownloadable(part: PlexMediaPart(key: "/library/parts/42/file.mkv", container: "mkv")))
        XCTAssertFalse(PlexDownloadSource.isDownloadable(part: PlexMediaPart(key: "", container: "mkv")))
        XCTAssertFalse(PlexDownloadSource.isDownloadable(part: PlexMediaPart(key: "http://evil/x", container: nil)))
    }

    // MARK: Routeur

    func testRouterSelectsSourceByPlaylistId() {
        let xMasked = XtreamURLFactory(credentials: creds).maskedStreamURLString(kind: .movie, id: "7", ext: "mp4")
        let plex = PlexDownloadResolver(serverLookup: { $0 == "srv1" ? self.server : nil },
                                        tokenLookup: { _ in "TKN" })
        let router = DownloadSourceRouter(xtream: XtreamDownloadSource { _ in self.creds }, plex: plex)

        XCTAssertEqual(router.resolve(record(masked: xMasked, playlistId: "pl1"))?.absoluteString,
                       "http://s.com/movie/bob/pw123/7.mp4")
        XCTAssertNotNil(router.resolve(record(masked: plexMasked, playlistId: "plex:srv1")))
        XCTAssertNil(router.resolve(record(masked: plexMasked, playlistId: "plex:inconnu")))
    }

    func testRouterNeverSendsPlexRecordToXtreamNorLeaksCredentials() {
        let router = DownloadSourceRouter(xtream: XtreamDownloadSource { _ in self.creds }, plex: nil)
        XCTAssertNil(router.resolve(record(masked: plexMasked, playlistId: "plex:srv1")))
    }
}
