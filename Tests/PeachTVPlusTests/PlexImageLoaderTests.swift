import XCTest
import UIKit
@testable import PeachTVPlus

/// Chargeur d'images Plex : requête émise, validation de réponse, absence de cache disque.
/// Sérialisé avec les autres tests utilisant `MockURLProtocol.handler` (état statique).
final class PlexImageLoaderTests: XCTestCase {
    // PNG 1x1 valide.
    private static let pngBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

    private var png: Data { Data(base64Encoded: Self.pngBase64)! }
    private let url = URL(string: "https://plex.example:32400/photo/:/transcode?url=%2Flibrary&X-Plex-Token=TKN")!

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func respond(_ status: Int, _ data: Data) {
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                             headerFields: ["Content-Type": "image/png"])!, data)
        }
    }

    func test_sessionParDefautEstSansCacheDisque() {
        let cfg = PlexImageLoader().session.configuration
        XCTAssertNil(cfg.urlCache)
        XCTAssertEqual(cfg.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func test_renvoieLesOctetsEtDecodeUneImage() async throws {
        respond(200, png)
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        let data = try await loader.data(from: url)
        XCTAssertEqual(data, png)
        XCTAssertNotNil(UIImage(data: data))
    }

    func test_requeteSansCacheLocal() async throws {
        var seen: URLRequest?
        MockURLProtocol.handler = { [png] request in
            seen = request
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                    headerFields: nil)!, png)
        }
        _ = try await PlexImageLoader(session: MockURLProtocol.session()).data(from: url)
        XCTAssertEqual(seen?.url, url)
        XCTAssertEqual(seen?.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func test_deuxDemandesProduisentDeuxRequetesReseau() async throws {
        var count = 0
        MockURLProtocol.handler = { [png] request in
            count += 1
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                    headerFields: nil)!, png)
        }
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        _ = try await loader.data(from: url)
        _ = try await loader.data(from: url)
        XCTAssertEqual(count, 2)
    }

    func test_statutHttpEnErreurTypee() async {
        respond(404, Data("x".utf8))
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        do {
            _ = try await loader.data(from: url)
            XCTFail("erreur attendue")
        } catch {
            XCTAssertEqual(error as? PlexImageError, .http(404))
        }
    }

    func test_corpsVideRefuse() async {
        respond(200, Data())
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        do {
            _ = try await loader.data(from: url)
            XCTFail("erreur attendue")
        } catch {
            XCTAssertEqual(error as? PlexImageError, .empty)
        }
    }

    func test_schemeNonHttpRefuse() async {
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        do {
            _ = try await loader.data(from: URL(string: "file:///etc/passwd")!)
            XCTFail("erreur attendue")
        } catch {
            XCTAssertEqual(error as? PlexImageError, .unsupportedScheme)
        }
    }

    func test_erreurReseauPropagee() async {
        MockURLProtocol.fail(URLError(.notConnectedToInternet))
        let loader = PlexImageLoader(session: MockURLProtocol.session())
        do {
            _ = try await loader.data(from: url)
            XCTFail("erreur attendue")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func test_modeleURLNilDonneEchecSansCrash() async {
        let model = await PlexImageModel()
        await model.load(nil, loader: PlexImageLoader(session: MockURLProtocol.session()),
                         cache: PlexImageMemoryCache())
        let phase = await model.phase
        if case .failure = phase {} else { XCTFail("phase .failure attendue") }
    }

    func test_modeleImageCorrompueDonneEchec() async {
        respond(200, Data("pas une image".utf8))
        let model = await PlexImageModel()
        await model.load(url, loader: PlexImageLoader(session: MockURLProtocol.session()),
                         cache: PlexImageMemoryCache())
        let phase = await model.phase
        if case .failure = phase {} else { XCTFail("phase .failure attendue") }
    }

    func test_modeleImageValideDonneSucces() async {
        respond(200, png)
        let model = await PlexImageModel()
        await model.load(url, loader: PlexImageLoader(session: MockURLProtocol.session()),
                         cache: PlexImageMemoryCache())
        let phase = await model.phase
        if case .success = phase {} else { XCTFail("phase .success attendue") }
    }
}
