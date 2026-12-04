import XCTest
@testable import PeachTVPlus

/// `PlexHomeViewModel` avec une source factice (aucun réseau).
@MainActor
final class PlexHomeViewModelTests: XCTestCase {

    private final class FakeSource: PlexHomeSource, @unchecked Sendable {
        var result: Result<[PlexHub], Error> = .success([])
        func homeHubs() async throws -> [PlexHub] { try result.get() }
        func imageURL(path: String, width: Int, height: Int) -> URL {
            URL(string: "https://example.invalid\(path)?w=\(width)&h=\(height)")!
        }
    }

    private func item(_ key: String) -> PlexItem {
        PlexItem(ratingKey: key, type: .movie, title: "Film \(key)", year: nil, thumbPath: "/t/\(key)",
                 artPath: nil, durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
    }

    private func hub(_ id: String, _ style: PlexHubStyle = .poster, items: [String]) -> PlexHub {
        PlexHub(id: id, title: id, style: style, items: items.map(item))
    }

    func testPhaseNoServerWhenSourceIsNil() async {
        let vm = PlexHomeViewModel(source: nil)
        XCTAssertEqual(vm.phase, .noServer)
        await vm.load()
        XCTAssertEqual(vm.phase, .noServer)
        XCTAssertTrue(vm.hubs.isEmpty)
    }

    func testPhaseEmptyWhenNoHubs() async {
        let source = FakeSource()
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .empty)
    }

    func testPhaseEmptyWhenAllHubsHaveNoItems() async {
        let source = FakeSource()
        source.result = .success([hub("a", items: []), hub("b", items: [])])
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .empty)
        XCTAssertTrue(vm.hubs.isEmpty)
    }

    func testLoadedExposesHubsInServerOrderAndDropsEmptyOnes() async {
        let source = FakeSource()
        source.result = .success([hub("home.continue", .hero, items: ["1"]),
                                  hub("vide", items: []),
                                  hub("home.recent", items: ["2", "3"])])
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.hubs.map(\.id), ["home.continue", "home.recent"])
        XCTAssertEqual(vm.hubs.first?.style, .hero)
    }

    func testTokenExpiredIsDistinctFromGenericError() async {
        let source = FakeSource()
        source.result = .failure(PlexError.tokenExpired)
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)

        source.result = .failure(PlexError.http(500))
        await vm.reload()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
        XCTAssertNotEqual(vm.phase, .tokenExpired)
    }

    func testNonPlexErrorGivesGenericError() async {
        struct Boom: Error {}
        let source = FakeSource()
        source.result = .failure(Boom())
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
    }

    func testReloadRecoversAfterError() async {
        let source = FakeSource()
        source.result = .failure(PlexError.tokenExpired)
        let vm = PlexHomeViewModel(source: source)
        await vm.load()
        source.result = .success([hub("a", items: ["1"])])
        await vm.reload()
        XCTAssertEqual(vm.phase, .loaded)
    }

    func testImageURLNilWithoutPathOrSource() {
        XCTAssertNil(PlexHomeViewModel(source: nil).imageURL(for: "/t/1", width: 10, height: 10))
        let vm = PlexHomeViewModel(source: FakeSource())
        XCTAssertNil(vm.imageURL(for: nil, width: 10, height: 10))
        XCTAssertNil(vm.imageURL(for: "", width: 10, height: 10))
        XCTAssertNotNil(vm.imageURL(for: "/t/1", width: 10, height: 10))
    }
}
