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

// MARK: - D3 : recherche multi-serveurs (sources factices, aucun réseau)

@MainActor
final class PlexMultiServerSearchTests: XCTestCase {

    private typealias Found = (movies: [PlexItem], shows: [PlexItem])

    /// Compteur de concurrence partagé entre sources.
    private final class Tracker: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private var _peak = 0
        var peak: Int { sync { _peak } }
        func enter() { sync { active += 1; _peak = max(_peak, active) } }
        func leave() { sync { active -= 1 } }
        private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    }

    private final class StubSource: PlexSearchSource, @unchecked Sendable {
        enum Behavior {
            case hits(Found)
            case fail(Error)
            case pause(Duration)   // honore l'annulation
            case hang              // IGNORE l'annulation jusqu'à `open()` (pire cas : transport sourd)
        }
        private let behavior: Behavior
        private let tracker: Tracker?
        private let lock = NSLock()
        private var gate: CheckedContinuation<Void, Never>?
        private var opened = false
        private var _calls = 0
        var calls: Int { sync { _calls } }

        init(_ behavior: Behavior, tracker: Tracker? = nil) {
            self.behavior = behavior
            self.tracker = tracker
        }

        func search(_ q: String) async throws -> Found {
            begin()
            defer { tracker?.leave() }
            switch behavior {
            case .hits(let found): return found
            case .fail(let error): throw error
            case .pause(let d):
                try await Task.sleep(for: d)
                return (movies: [], shows: [])
            case .hang:
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in park(c) }
                return (movies: [], shows: [])
            }
        }

        func open() {
            let c: CheckedContinuation<Void, Never>? = sync { opened = true; let g = gate; gate = nil; return g }
            c?.resume()
        }

        private func begin() { tracker?.enter(); sync { _calls += 1 } }
        private func park(_ c: CheckedContinuation<Void, Never>) {
            let resumeNow: Bool = sync { if opened { return true }; gate = c; return false }
            if resumeNow { c.resume() }
        }
        private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    }

    @MainActor private final class Collector { var ids: [String] = [] }

    private func item(_ key: String, _ type: PlexItemType = .movie) -> PlexItem {
        PlexItem(ratingKey: key, type: type, title: "T\(key)", year: nil, thumbPath: nil,
                 artPath: nil, durationMs: nil, viewOffsetMs: nil, viewCount: nil, summary: nil, rating: nil)
    }

    private func entry(_ id: String, _ name: String, _ source: PlexSearchSource) -> PlexSearchEntry {
        PlexSearchEntry(serverId: id, serverName: name, source: source)
    }

    private func okSource(_ key: String = "1") -> StubSource {
        StubSource(.hits(([item(key)], [item("s" + key, .show)])))
    }

    private func makeVM(_ entries: [PlexSearchEntry],
                        timeout: Duration = .milliseconds(80)) -> PlexSearchViewModel {
        PlexSearchViewModel(entries: entries, debounce: .zero, serverTimeout: timeout)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // 1 serveur = comportement historique
    func testSingleServerBehavesLikeBefore() async {
        let vm = makeVM([entry("a", "Salon", okSource())])
        XCTAssertFalse(vm.isMultiServer)
        vm.update(query: "matrix")
        XCTAssertEqual(vm.phase, .loading)
        await vm.settle()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.plexMovieResults.map(\.ratingKey), ["1"])
        XCTAssertEqual(vm.plexSeriesResults.map(\.ratingKey), ["s1"])
        XCTAssertEqual(vm.failedCount, 0)
    }

    // 4 serveurs : 1 OK, 1 lent (timeout), 1 refusé (accessDenied), 1 jeton expiré
    func testMixedServersSlowDeniedAndExpired() async {
        let slow = StubSource(.hang)
        let vm = makeVM([
            entry("ok", "Cinéma", okSource()),
            entry("slow", "Lent", slow),
            entry("deny", "Refusé", StubSource(.fail(PlexError.accessDenied(403)))),
            entry("exp", "Expiré", StubSource(.fail(PlexError.tokenExpired))),
        ])
        vm.update(query: "matrix")
        await vm.settle()                       // le lent est coupé à 80 ms, sans attendre `open()`
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.state.sections.map(\.serverId), ["ok"])
        XCTAssertEqual(vm.failedCount, 3)
        XCTAssertEqual(vm.state.unreachableCount, 2)               // lent + refusé : « n'ont pas répondu »
        XCTAssertEqual(vm.state.tokenExpiredServers.map { $0.serverId }, ["exp"])   // jamais mélangé avec accessDenied
        slow.open()
    }

    func testAccessDeniedIsNeverTokenExpired() {
        XCTAssertEqual(PlexSearchFailure.classify(PlexError.accessDenied(402)).kind, .other)
        XCTAssertEqual(PlexSearchFailure.classify(PlexError.tokenExpired).kind, .tokenExpired)
        XCTAssertEqual(PlexSearchFailure.classify(PlexError.http(500)).kind, .other)
    }

    func testAllServersFailGivesError() async {
        let vm = makeVM([
            entry("a", "A", StubSource(.fail(PlexError.http(500)))),
            entry("b", "B", StubSource(.fail(PlexError.accessDenied(403)))),
            entry("c", "C", StubSource(.fail(PlexError.tokenExpired))),
        ])
        vm.update(query: "matrix")
        await vm.settle()
        if case .error(let message) = vm.phase {
            XCTAssertEqual(message, vm.state.allFailedMessage)
        } else { XCTFail("attendu .error, obtenu \(vm.phase)") }
        XCTAssertFalse(vm.hasResults)
        XCTAssertTrue(vm.hasVisibleContent)
    }

    func testAllTokenExpiredGivesTokenExpiredPhase() async {
        let vm = makeVM([
            entry("a", "A", StubSource(.fail(PlexError.tokenExpired))),
            entry("b", "B", StubSource(.fail(PlexError.tokenExpired))),
        ])
        vm.update(query: "matrix")
        await vm.settle()
        XCTAssertEqual(vm.phase, .tokenExpired)
    }

    func testSectionsSortedByServerNameNotByActiveOrResponseOrder() async {
        let vm = makeVM([
            entry("1", "Zeta", okSource("1")),
            entry("2", "banane", okSource("2")),
            entry("3", "Alpha", okSource("3")),
        ])
        vm.update(query: "matrix")
        await vm.settle()
        XCTAssertEqual(vm.state.sections.map(\.serverName), ["Alpha", "banane", "Zeta"])
    }

    func testEmptyServerDoesNotMakeASection() async {
        let vm = makeVM([
            entry("1", "Vide", StubSource(.hits(([], [])))),
            entry("2", "Plein", okSource()),
        ])
        vm.update(query: "matrix")
        await vm.settle()
        XCTAssertEqual(vm.state.sections.map(\.serverId), ["2"])
        XCTAssertEqual(vm.failedCount, 0)
    }

    // Publication progressive : la section rapide s'affiche pendant que le lent attend encore.
    func testProgressivePublication() async {
        let slow = StubSource(.hang)
        let vm = makeVM([
            entry("fast", "Zeta", okSource("f")),
            entry("slow", "Alpha", slow),
        ], timeout: .seconds(30))
        vm.update(query: "matrix")
        await waitUntil { vm.state.sections.count == 1 }
        XCTAssertEqual(vm.state.sections.map(\.serverId), ["fast"])
        XCTAssertEqual(vm.phase, .loading)          // le lent n'a pas répondu
        slow.open()
        await vm.settle()
        XCTAssertEqual(vm.phase, .loaded)
        XCTAssertEqual(vm.state.sections.map(\.serverId), ["fast"])   // le lent n'a rien trouvé
    }

    // Fenêtre glissante : jamais plus de 3 requêtes simultanées, et 3 sont bien atteintes.
    func testConcurrencyIsBoundedToThree() async {
        let tracker = Tracker()
        let entries = (0..<8).map { i in
            entry("s\(i)", "S\(i)", StubSource(.pause(.milliseconds(30)), tracker: tracker))
        }
        let collector = Collector()
        await PlexMultiServerSearch.run(entries: entries, query: "ab") { outcome in
            collector.ids.append(outcome.serverId)
        }
        XCTAssertEqual(collector.ids.count, 8)
        XCTAssertEqual(tracker.peak, 3)
    }

    func testTimeoutDoesNotWaitForADeafSource() async {
        let deaf = StubSource(.hang)
        let started = ContinuousClock.now
        let attempt = await PlexMultiServerSearch.attempt(deaf, query: "ab", timeout: .milliseconds(60))
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        if case .failed(let failure) = attempt { XCTAssertEqual(failure.kind, .other) }
        else { XCTFail("attendu un échec de timeout") }
        deaf.open()
    }

    // Annulation : une requête remplacée / raccourcie ne publie plus rien, même si les serveurs répondent après.
    func testCancellationPublishesNothingAfterwards() async {
        let a = StubSource(.hang), b = StubSource(.hang)
        let vm = makeVM([entry("a", "A", a), entry("b", "B", b)], timeout: .seconds(30))
        vm.update(query: "matrix")
        await waitUntil { a.calls == 1 && b.calls == 1 }
        vm.update(query: "m")                       // trop court : annule et vide
        XCTAssertEqual(vm.phase, .idle)
        a.open(); b.open()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(vm.hasResults)
        XCTAssertEqual(vm.phase, .idle)
        XCTAssertEqual(vm.failedCount, 0)
    }

    // Les ratingKey se recoupent entre serveurs : l'identité de rangée inclut le serveur.
    func testRowIdentityIncludesServerId() async {
        let vm = makeVM([entry("a", "A", okSource("42")), entry("b", "B", okSource("42"))])
        vm.update(query: "matrix")
        await vm.settle()
        let ids = vm.state.sections.flatMap(\.rows).map(\.id)
        XCTAssertEqual(ids.count, 4)
        XCTAssertEqual(Set(ids).count, 4)
    }

    func testMoviesComeBeforeShowsInASection() async {
        let vm = makeVM([entry("a", "A", okSource("1")), entry("b", "B", okSource("2"))])
        vm.update(query: "matrix")
        await vm.settle()
        let rows = vm.state.sections.first?.rows ?? []
        XCTAssertEqual(rows.map(\.isShow), [false, true])
    }
}
