import XCTest
@testable import PeachTVPlus

/// `PlexLibraryViewModel` avec une source factice (aucun réseau).
@MainActor
final class PlexLibraryViewModelTests: XCTestCase {

    private struct Call: Equatable {
        let sort: PlexSort?
        let unwatchedOnly: Bool
        let offset: Int
        let limit: Int
    }

    /// Source paginée : sert `all` par tranches ; `failure` (si défini) est levé à la place.
    private final class FakeSource: PlexLibrarySource, @unchecked Sendable {
        var all: [PlexItem] = []
        var failure: Error?
        var calls: [Call] = []

        func libraryPage(_ library: PlexLibrary, sort: PlexSort?, unwatchedOnly: Bool,
                         offset: Int, limit: Int) async throws -> PlexItemPage {
            calls.append(Call(sort: sort, unwatchedOnly: unwatchedOnly, offset: offset, limit: limit))
            if let failure { throw failure }
            let slice = Array(all.dropFirst(offset).prefix(limit))
            return PlexItemPage(items: slice, rawCount: slice.count)
        }
        func imageURL(path: String, width: Int, height: Int) -> URL {
            URL(string: "https://example.invalid\(path)?w=\(width)&h=\(height)")!
        }
    }

    private let library = PlexLibrary(id: "1", title: "Films", type: .movie)

    private func item(_ key: String) -> PlexItem {
        PlexItem(ratingKey: key, type: .movie, title: "Film \(key)", year: nil, thumbPath: "/t/\(key)",
                 artPath: nil, durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
    }

    private func items(_ count: Int) -> [PlexItem] {
        (0..<count).map { item(String($0)) }
    }

    private func makeVM(_ source: PlexLibrarySource?, pageSize: Int = 3) -> PlexLibraryViewModel {
        PlexLibraryViewModel(library: library, source: source, pageSize: pageSize)
    }

    func testLoadPopulatesItemsInServerOrder() async {
        let source = FakeSource()
        source.all = items(2)
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.items.map(\.ratingKey), ["0", "1"])
        XCTAssertFalse(vm.canLoadMore)
        // Défaut = « Ajout récent » (Android v1.21).
        XCTAssertEqual(vm.sort, .addedAt)
        XCTAssertEqual(source.calls, [Call(sort: .addedAt, unwatchedOnly: false, offset: 0, limit: 3)])
    }

    func testEmptyLibraryYieldsEmptyPhase() async {
        let vm = makeVM(FakeSource())
        await vm.load()
        XCTAssertEqual(vm.phase, .empty)
        XCTAssertTrue(vm.items.isEmpty)
    }

    func testNoSourceYieldsNoServer() async {
        let vm = makeVM(nil)
        XCTAssertEqual(vm.phase, .noServer)
        await vm.load()
        XCTAssertEqual(vm.phase, .noServer)
        XCTAssertNil(vm.imageURL(for: "/t/1", width: 10, height: 10))
    }

    func testChangeSortReloadsFromStartWithNewSort() async {
        let source = FakeSource()
        source.all = items(5)
        let vm = makeVM(source)
        await vm.load()
        await vm.loadMore()
        await vm.changeSort(.titleAsc)
        XCTAssertEqual(vm.sort, .titleAsc)
        XCTAssertEqual(source.calls.last, Call(sort: .titleAsc, unwatchedOnly: false, offset: 0, limit: 3))
        XCTAssertEqual(vm.items.count, 3)          // repart de la première page
    }

    func testChangeToSameSortDoesNotRequery() async {
        let source = FakeSource()
        source.all = items(1)
        let vm = makeVM(source)
        await vm.load()
        await vm.changeSort(.addedAt)       // = défaut courant
        XCTAssertEqual(source.calls.count, 1)
    }

    func testUnwatchedFilterRequeries() async {
        let source = FakeSource()
        source.all = items(1)
        let vm = makeVM(source)
        await vm.load()
        await vm.setUnwatchedOnly(true)
        XCTAssertTrue(vm.unwatchedOnly)
        XCTAssertEqual(source.calls.last, Call(sort: .addedAt, unwatchedOnly: true, offset: 0, limit: 3))
    }

    func testPaginationAppendsNextPageUntilExhausted() async {
        let source = FakeSource()
        source.all = items(7)               // pages de 3 : 3 + 3 + 1
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.items.count, 3)
        XCTAssertTrue(vm.canLoadMore)
        await vm.loadMore()
        XCTAssertEqual(vm.items.count, 6)
        XCTAssertTrue(vm.canLoadMore)
        await vm.loadMore()
        XCTAssertEqual(vm.items.map(\.ratingKey), ["0", "1", "2", "3", "4", "5", "6"])
        XCTAssertFalse(vm.canLoadMore)
        XCTAssertEqual(source.calls.map(\.offset), [0, 3, 6])
        await vm.loadMore()                  // plus rien : aucune requête de plus
        XCTAssertEqual(source.calls.count, 3)
    }

    func testPaginationDropsDuplicatesAcrossPages() async {
        let source = FakeSource()
        source.all = [item("a"), item("b"), item("c"), item("c"), item("d"), item("e")]
        let vm = makeVM(source)
        await vm.load()
        await vm.loadMore()
        XCTAssertEqual(vm.items.map(\.ratingKey), ["a", "b", "c", "d", "e"])
    }

    func testLoadMoreIfNeededOnlyNearTheEnd() async {
        let source = FakeSource()
        source.all = items(200)
        let vm = PlexLibraryViewModel(library: library, source: source, pageSize: 60)
        await vm.load()
        await vm.loadMoreIfNeeded(after: vm.items[0])       // loin de la fin
        XCTAssertEqual(source.calls.count, 1)
        await vm.loadMoreIfNeeded(after: vm.items[55])      // dans les 12 derniers
        XCTAssertEqual(source.calls.count, 2)
        XCTAssertEqual(vm.items.count, 120)
    }

    func testTokenExpiredIsDistinctPhase() async {
        let source = FakeSource()
        source.failure = PlexError.tokenExpired
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .tokenExpired)
        XCTAssertTrue(vm.items.isEmpty)
    }

    func testTokenExpiredWhileLoadingMoreSwitchesPhase() async {
        let source = FakeSource()
        source.all = items(6)
        let vm = makeVM(source)
        await vm.load()
        source.failure = PlexError.tokenExpired
        await vm.loadMore()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    func testOtherErrorGivesErrorPhaseWithFrenchMessage() async {
        let source = FakeSource()
        source.failure = PlexError.http(500)
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .error(PlexError.http(500).frenchMessage))
    }

    func testAccessDeniedIsErrorPhaseNotTokenExpired() async {
        let source = FakeSource()
        source.failure = PlexError.accessDenied(403)
        let vm = makeVM(source)
        await vm.load()
        XCTAssertEqual(vm.phase, .error(PlexError.accessDenied(403).frenchMessage))
        XCTAssertNotEqual(vm.phase, .tokenExpired)      // donc pas de bouton « Corriger »
    }

    func testLoadMoreFailureKeepsItemsAndFlagsRetry() async {
        let source = FakeSource()
        source.all = items(6)
        let vm = makeVM(source)
        await vm.load()
        source.failure = PlexError.transport("délai dépassé")
        await vm.loadMore()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.items.count, 3)
        XCTAssertTrue(vm.loadMoreFailed)
        source.failure = nil
        await vm.loadMore()
        XCTAssertFalse(vm.loadMoreFailed)
        XCTAssertEqual(vm.items.count, 6)
    }

    func testImageURLBuiltFromSourceWhenPathPresent() async {
        let vm = makeVM(FakeSource())
        XCTAssertNotNil(vm.imageURL(for: "/t/1", width: 324, height: 486))
        XCTAssertNil(vm.imageURL(for: nil, width: 324, height: 486))
        XCTAssertNil(vm.imageURL(for: "", width: 324, height: 486))
    }
}
