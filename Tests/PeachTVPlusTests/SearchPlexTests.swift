import XCTest
@testable import PeachTVPlus

/// `PlexSearchViewModel` avec une source factice (aucun réseau). La recherche locale FTS vit dans
/// `SearchViewModel` (non modifié) : l'isolation est structurelle — le volet Plex ne touche jamais
/// aux résultats locaux, même en erreur.
@MainActor
final class SearchPlexTests: XCTestCase {

    private typealias Found = (movies: [PlexItem], shows: [PlexItem])

    private final class FakeSource: PlexSearchSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _queries: [String] = []
        private var _results: [String: Result<Found, Error>] = [:]
        private var _gates: [String: CheckedContinuation<Void, Never>] = [:]
        private var _blocked: Set<String> = []

        var queries: [String] { sync { _queries } }

        func setResult(_ q: String, _ r: Result<Found, Error>) { sync { _results[q] = r } }
        func block(_ q: String) { sync { _blocked.insert(q) } }
        func release(_ q: String) { sync { _gates.removeValue(forKey: q) }?.resume() }

        func search(_ q: String) async throws -> Found {
            let shouldBlock = record(q)
            if shouldBlock {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in store(c, for: q) }
            }
            let empty: Found = (movies: [], shows: [])
            let stored: Result<Found, Error>? = sync { _results[q] }
            return try (stored ?? .success(empty)).get()
        }

        // Sections synchrones : `NSLock.lock()` est interdit dans un contexte `async`.
        private func record(_ q: String) -> Bool { sync { _queries.append(q); return _blocked.contains(q) } }
        private func store(_ c: CheckedContinuation<Void, Never>, for q: String) { sync { _gates[q] = c } }
        private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    }

    private func item(_ key: String, _ type: PlexItemType) -> PlexItem {
        PlexItem(ratingKey: key, type: type, title: "T\(key)", year: nil, thumbPath: nil,
                 artPath: nil, durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
    }

    private func makeVM(_ source: PlexSearchSource?, debounce: Duration = .zero) -> PlexSearchViewModel {
        PlexSearchViewModel(source: source, debounce: debounce)
    }

    /// Cède la main jusqu'à ce que la source ait reçu `count` requêtes (borné : pas de boucle infinie).
    private func waitForQueries(_ source: FakeSource, count: Int) async {
        for _ in 0..<500 where source.queries.count < count { await Task.yield() }
    }

    func testQueryFillsPlexSections() async {
        let source = FakeSource()
        source.setResult("matrix", .success(([item("1", .movie)], [item("2", .show)])))
        let vm = makeVM(source)
        vm.update(query: "matrix")
        XCTAssertEqual(vm.phase, .loading)
        await vm.settle()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.plexMovieResults.map(\.ratingKey), ["1"])
        XCTAssertEqual(vm.plexSeriesResults.map(\.ratingKey), ["2"])
        XCTAssertTrue(vm.hasVisibleContent)
    }

    func testQueryShorterThanTwoCharactersDoesNothing() async {
        let source = FakeSource()
        let vm = makeVM(source)
        vm.update(query: "a")
        await vm.settle()
        vm.update(query: "  b ")
        await vm.settle()
        XCTAssertTrue(source.queries.isEmpty)
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertFalse(vm.hasVisibleContent)
    }

    func testShorteningQueryClearsPlexResults() async {
        let source = FakeSource()
        source.setResult("ab", .success(([item("1", .movie)], [])))
        let vm = makeVM(source)
        vm.update(query: "ab")
        await vm.settle()
        XCTAssertTrue(vm.hasResults)
        vm.update(query: "a")
        XCTAssertFalse(vm.hasResults)
        XCTAssertEqual(vm.phase, .idle)
    }

    func testNoPlexServerMeansNoPlexSectionAndNoWork() async {
        let vm = makeVM(nil)
        XCTAssertFalse(vm.isEnabled)
        vm.update(query: "matrix")
        await vm.settle()
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertFalse(vm.hasResults)
        XCTAssertFalse(vm.hasVisibleContent)
    }

    func testDebounceKeepsOnlyTheLastQuery() async {
        let source = FakeSource()
        source.setResult("abc", .success(([item("9", .movie)], [])))
        let vm = makeVM(source, debounce: .milliseconds(200))
        vm.update(query: "ab")
        vm.update(query: "abc")     // remplace "ab" avant la fin du débounce → "ab" annulée
        await vm.settle()
        XCTAssertEqual(source.queries, ["abc"])
        XCTAssertEqual(vm.plexMovieResults.map(\.ratingKey), ["9"])
    }

    func testStaleResponseIsIgnoredWhenQueryChanged() async {
        let source = FakeSource()
        source.block("ab")
        source.setResult("ab", .success(([item("old", .movie)], [])))
        source.setResult("abc", .success(([item("new", .movie)], [])))
        let vm = makeVM(source)
        vm.update(query: "ab")
        await waitForQueries(source, count: 1)    // "ab" est parti et attend sa réponse
        vm.update(query: "abc")
        await vm.settle()
        XCTAssertEqual(vm.plexMovieResults.map(\.ratingKey), ["new"])
        source.release("ab")                      // la réponse obsolète arrive après coup
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(vm.plexMovieResults.map(\.ratingKey), ["new"])
        XCTAssertEqual(vm.phase, .loaded)
    }

    func testTokenExpiredPutsSectionInDiscreetErrorAndClearsPlexResults() async {
        let source = FakeSource()
        source.setResult("ab", .success(([item("1", .movie)], [])))
        source.setResult("abc", .failure(PlexError.tokenExpired))
        let vm = makeVM(source)
        vm.update(query: "ab")
        await vm.settle()
        vm.update(query: "abc")
        await vm.settle()
        XCTAssertEqual(vm.phase, .tokenExpired)
        XCTAssertFalse(vm.hasResults)
        XCTAssertTrue(vm.hasVisibleContent)      // la section d'erreur reste visible
    }

    func testOtherPlexErrorGivesMessageAndGenericErrorToo() async {
        struct Boom: Error {}
        let source = FakeSource()
        source.setResult("ab", .failure(PlexError.http(500)))
        source.setResult("cd", .failure(Boom()))
        let vm = makeVM(source)
        vm.update(query: "ab")
        await vm.settle()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
        vm.update(query: "cd")
        await vm.settle()
        if case .error = vm.phase {} else { XCTFail("attendu .error, obtenu \(vm.phase)") }
    }

    func testEmptyPlexResultLeavesNothingVisible() async {
        // Non-régression : Plex vide → `hasVisibleContent` faux → `SearchView` retombe sur
        // « Aucun résultat » exactement comme avant quand le local est vide aussi.
        let source = FakeSource()
        let vm = makeVM(source)
        vm.update(query: "zzz")
        await vm.settle()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertFalse(vm.hasVisibleContent)
    }
}
