import XCTest
@testable import PeachTVPlus

/// Plan de décision PUR (table de scénarios, temps injecté) + exécuteur avec sonde factice.
/// Aucun réseau réel. Les tests d'exécuteur utilisent des marges larges (≥ 500 ms) contre l'instabilité CI.
final class PlexConnectionPlanTests: XCTestCase {

    private let local  = PlexConnection(url: URL(string: "https://192-168-1-5.abc.plex.direct:32400")!, isLocal: true, isRelay: false)
    private let direct = PlexConnection(url: URL(string: "https://203-0-113-9.abc.plex.direct:32400")!, isLocal: false, isRelay: false)
    private let relay  = PlexConnection(url: URL(string: "https://10-0-0-1.abc.plex.direct:8443")!, isLocal: false, isRelay: true)

    private func plan(_ c: [PlexConnection]) -> PlexConnectionPlan {
        PlexConnectionPlan(connections: c, relayGrace: 1.5, localGrace: 0.5)
    }

    func testConstantsMatchSpec() {
        XCTAssertEqual(PlexConnectionPlan.probeTimeout, 8)
        XCTAssertEqual(PlexConnectionPlan.relayGrace, 1.5)
    }

    func testEmptyPlanIsUnreachable() {
        var p = plan([])
        XCTAssertEqual(p.start(), .failed(.unreachable))
    }

    func testFastDirectWinsImmediatelyEvenIfRelayPending() {
        var p = plan([direct, relay])
        XCTAssertEqual(p.start(), .wait(deadline: nil))
        XCTAssertEqual(p.record(.success, forCandidate: 0, at: 0.1), .resolved(direct))
    }

    func testSlowDirectWithFastRelayWaitsRelayGrace() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.25), .wait(deadline: 1.75))
        XCTAssertEqual(p.evaluate(at: 1.0), .wait(deadline: 1.75))
        // La directe répond dans la grâce : elle gagne.
        XCTAssertEqual(p.record(.success, forCandidate: 0, at: 1.2), .resolved(direct))
    }

    func testRelayWinsWhenGraceElapsesWithoutDirect() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.success, forCandidate: 1, at: 0.25)
        XCTAssertEqual(p.evaluate(at: 1.75), .resolved(relay))
    }

    func testRelayTakenImmediatelyWhenAllDirectsFailed() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.25), .wait(deadline: 1.75))
        XCTAssertEqual(p.record(.failure(.unreachable), forCandidate: 0, at: 0.5), .resolved(relay))
    }

    func testRelayFirstThenDirectFailureOrderIndependent() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.failure(.timeout), forCandidate: 0, at: 0.1), .wait(deadline: nil))
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.3), .resolved(relay))
    }

    func testLocalPreferredOverRemoteDirectWithinShortGrace() {
        var p = plan([local, direct])
        _ = p.start()
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.125), .wait(deadline: 0.625))
        XCTAssertEqual(p.record(.success, forCandidate: 0, at: 0.25), .resolved(local))
    }

    func testRemoteDirectTakenWhenLocalGraceElapses() {
        var p = plan([local, direct])
        _ = p.start()
        _ = p.record(.success, forCandidate: 1, at: 0.125)
        XCTAssertEqual(p.evaluate(at: 0.625), .resolved(direct))
    }

    func testUnauthorizedStopsEverythingWhileOthersPending() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.failure(.unauthorized), forCandidate: 0, at: 0.1), .failed(.unauthorized))
    }

    func testUnauthorizedIgnoredWhenAResponseIsAlreadyHeld() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.success, forCandidate: 1, at: 0.1)
        // Un 401 isolé (autre serveur à une vieille adresse) ne doit pas annuler une réponse valide.
        XCTAssertEqual(p.record(.failure(.unauthorized), forCandidate: 0, at: 0.2), .resolved(relay))
    }

    func testDeniedMemorizedAndPrimesOverTimeout() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.failure(.denied(403)), forCandidate: 0, at: 0.2), .wait(deadline: nil))
        XCTAssertEqual(p.record(.failure(.timeout), forCandidate: 1, at: 8), .failed(.accessDenied(403)))
    }

    func testDeniedPrimesEvenWhenTimeoutCameFirst() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.failure(.timeout), forCandidate: 0, at: 8)
        XCTAssertEqual(p.record(.failure(.denied(451)), forCandidate: 1, at: 8.1), .failed(.accessDenied(451)))
    }

    func testSuccessBeatsMemorizedDenied() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.failure(.denied(403)), forCandidate: 0, at: 0.1)
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.2), .resolved(relay))
    }

    func testAllLocalAndDeadMeansLocalOnly() {
        let local2 = PlexConnection(url: URL(string: "http://192.168.1.5:32400")!, isLocal: true, isRelay: false)
        var p = plan([local, local2])
        _ = p.start()
        _ = p.record(.failure(.timeout), forCandidate: 0, at: 8)
        XCTAssertEqual(p.record(.failure(.unreachable), forCandidate: 1, at: 8), .failed(.localOnly))
    }

    func testNonLocalAllDeadIsUnreachable() {
        var p = plan([local, direct, relay])
        _ = p.start()
        _ = p.record(.failure(.timeout), forCandidate: 0, at: 8)
        _ = p.record(.failure(.timeout), forCandidate: 1, at: 8)
        XCTAssertEqual(p.record(.failure(.timeout), forCandidate: 2, at: 8), .failed(.unreachable))
    }

    func testAllSkippedIsConsentMissing() {
        var p = plan([local, direct])
        _ = p.record(.failure(.skipped), forCandidate: 0, at: 0)
        XCTAssertEqual(p.record(.failure(.skipped), forCandidate: 1, at: 0), .failed(.consentMissing))
    }

    func testDecisionIsFinalAndIdempotent() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.success, forCandidate: 0, at: 0.1), .resolved(direct))
        // Événements tardifs (ex. sonde annulée qui finit) : sans effet.
        XCTAssertEqual(p.record(.failure(.unauthorized), forCandidate: 1, at: 0.2), .resolved(direct))
        XCTAssertEqual(p.record(.success, forCandidate: 99, at: 0.3), .resolved(direct))
    }

    func testIdentityMismatchOnlyGivesDedicatedResolution() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.failure(.identityMismatch), forCandidate: 0, at: 0)
        XCTAssertEqual(p.record(.failure(.identityMismatch), forCandidate: 1, at: 0), .failed(.identityMismatch))
    }

    func testIdentityMismatchDoesNotStopResolutionAndOtherConnectionWins() {
        var p = plan([direct, relay])
        _ = p.start()
        XCTAssertEqual(p.record(.failure(.identityMismatch), forCandidate: 0, at: 0), .wait(deadline: nil))
        XCTAssertEqual(p.record(.success, forCandidate: 1, at: 0.1), .resolved(relay))
    }

    func testIdentityMismatchMixedWithTimeoutIsUnreachable() {
        var p = plan([direct, relay])
        _ = p.start()
        _ = p.record(.failure(.identityMismatch), forCandidate: 0, at: 0)
        XCTAssertEqual(p.record(.failure(.timeout), forCandidate: 1, at: 8), .failed(.unreachable))
    }

    func testClassifyErrors() {
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.tokenExpired), .unauthorized)
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.accessDenied(403)), .denied(403))
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.http(401)), .unauthorized)
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.http(451)), .denied(451))
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.http(404)), .unreachable)
        XCTAssertEqual(PlexProbeFailure.classify(PlexError.transport("x")), .unreachable)
        XCTAssertEqual(PlexProbeFailure.classify(URLError(.timedOut)), .timeout)
        XCTAssertEqual(PlexProbeFailure.classify(URLError(.cannotConnectToHost)), .unreachable)
        XCTAssertNil(PlexProbeFailure.classify(CancellationError()))
        XCTAssertNil(PlexProbeFailure.classify(URLError(.cancelled)))
    }
}

// MARK: - Exécuteur (sonde factice)

/// Journal thread-safe des appels de sonde. Verrou dans des helpers SYNCHRONES uniquement.
private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var called: [String] = []
    private var cancelled: [String] = []

    func recordCall(_ host: String) { lock.lock(); called.append(host); lock.unlock() }
    func recordCancel(_ host: String) { lock.lock(); cancelled.append(host); lock.unlock() }
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return called }
    var cancels: [String] { lock.lock(); defer { lock.unlock() }; return cancelled }
}

private enum Behavior: Sendable {
    case ok(afterMs: Int)
    case fail(Error, afterMs: Int)
    case hang
}

final class PlexConnectionResolverTests: XCTestCase {

    private func conn(_ host: String, scheme: String = "https", local: Bool = false, relay: Bool = false) -> PlexConnection {
        PlexConnection(url: URL(string: "\(scheme)://\(host):32400")!, isLocal: local, isRelay: relay)
    }

    private func server(_ c: [PlexConnection]) -> PlexServer {
        PlexServer(id: "s", name: "S", address: c.first!.url, isLocal: c.first!.isLocal, connections: c)
    }

    private func makeConsent(granting hosts: [String] = []) -> CleartextConsent {
        let defaults = UserDefaults(suiteName: "test.resolver.\(UUID().uuidString)")!
        let consent = CleartextConsent(defaults: defaults)
        hosts.forEach { consent.grant(host: $0) }
        return consent
    }

    private func resolver(consent: CleartextConsent? = nil, timeout: TimeInterval = 5,
                          relayGrace: TimeInterval = 1.0, localGrace: TimeInterval = 0.4) -> PlexConnectionResolver {
        PlexConnectionResolver(consent: consent ?? makeConsent(), clientId: "test-client",
                               session: PlexSession.uncached, probeTimeout: timeout,
                               relayGrace: relayGrace, localGrace: localGrace)
    }

    private func probe(_ behaviors: [String: Behavior], log: ProbeLog) -> PlexConnectionProbe {
        { url in
            let host = url.host ?? "?"
            log.recordCall(host)
            do {
                switch behaviors[host] ?? .hang {
                case .ok(let ms):
                    try await Task.sleep(for: .milliseconds(ms))
                case .fail(let error, let ms):
                    try await Task.sleep(for: .milliseconds(ms))
                    throw error
                case .hang:
                    try await Task.sleep(for: .seconds(60))
                }
            } catch is CancellationError {
                log.recordCancel(host)
                throw CancellationError()
            }
        }
    }

    func testFastDirectWinsAndRemainingProbesAreCancelled() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let result = await resolver().resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .ok(afterMs: 10), "relay.example": .hang], log: log))
        XCTAssertEqual(result, .resolved(d))
        XCTAssertEqual(log.cancels, ["relay.example"])
    }

    func testSlowDirectBeatsFastRelayWithinGrace() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        // Grâce 5 s (le test se termine dès la directe à ~300 ms) : marge ≥ 4,5 s contre un runner CI chargé.
        let result = await resolver(relayGrace: 5.0).resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .ok(afterMs: 300), "relay.example": .ok(afterMs: 10)], log: log))
        XCTAssertEqual(result, .resolved(d))
    }

    func testRelayTakenAfterGraceWhenDirectNeverAnswers() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let result = await resolver(relayGrace: 0.3).resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .hang, "relay.example": .ok(afterMs: 10)], log: log))
        XCTAssertEqual(result, .resolved(r))
        XCTAssertEqual(log.cancels, ["direct.example"])
    }

    func testRelayTakenAtOnceWhenAllDirectsFailed() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let started = Date()
        let result = await resolver(relayGrace: 10).resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .fail(PlexError.transport("x"), afterMs: 30),
                          "relay.example": .ok(afterMs: 10)], log: log))
        XCTAssertEqual(result, .resolved(r))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)     // n'a pas attendu la grâce de 10 s
    }

    func testUnauthorizedStopsAllProbes() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let result = await resolver().resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .fail(PlexError.tokenExpired, afterMs: 10), "relay.example": .hang], log: log))
        XCTAssertEqual(result, .unauthorized)
        XCTAssertEqual(log.cancels, ["relay.example"])
    }

    func testDeniedPrimesOverTimeout() async {
        let d = conn("direct.example"), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let result = await resolver(timeout: 0.3).resolve(
            server: server([d, r]), token: "T",
            probe: probe(["direct.example": .fail(PlexError.accessDenied(403), afterMs: 10), "relay.example": .hang], log: log))
        XCTAssertEqual(result, .accessDenied(403))
    }

    func testAllHungProbesTimeOutAsUnreachable() async {
        let log = ProbeLog()
        let result = await resolver(timeout: 0.3).resolve(
            server: server([conn("a.example"), conn("b.example", relay: true)]), token: "T",
            probe: probe([:], log: log))
        XCTAssertEqual(result, .unreachable)
    }

    // MARK: - Consentement HTTP

    func testHttpConnectionWithoutConsentIsSkippedNeverProbed() async {
        let h = conn("lan.example", scheme: "http", local: true), r = conn("relay.example", relay: true)
        let log = ProbeLog()
        let result = await resolver().resolve(
            server: server([h, r]), token: "T",
            probe: probe(["lan.example": .ok(afterMs: 1), "relay.example": .ok(afterMs: 10)], log: log))
        XCTAssertEqual(result, .resolved(r))
        XCTAssertEqual(log.calls, ["relay.example"])          // aucune requête en clair
    }

    func testOnlyHttpWithoutConsentIsConsentMissing() async {
        let log = ProbeLog()
        let result = await resolver().resolve(
            server: server([conn("lan.example", scheme: "http", local: true)]), token: "T",
            probe: probe(["lan.example": .ok(afterMs: 1)], log: log))
        XCTAssertEqual(result, .consentMissing)
        XCTAssertTrue(log.calls.isEmpty)
    }

    func testHttpConnectionWithConsentIsProbed() async {
        let h = conn("lan.example", scheme: "http", local: true)
        let log = ProbeLog()
        let result = await resolver(consent: makeConsent(granting: ["lan.example"])).resolve(
            server: server([h]), token: "T",
            probe: probe(["lan.example": .ok(afterMs: 1)], log: log))
        XCTAssertEqual(result, .resolved(h))
    }

    func testHttpRelayIsNeverProbedEvenWithConsent() async {
        let badRelay = conn("relay.example", scheme: "http", relay: true)
        let log = ProbeLog()
        let result = await resolver(consent: makeConsent(granting: ["relay.example"])).resolve(
            server: server([badRelay]), token: "T",
            probe: probe(["relay.example": .ok(afterMs: 1)], log: log))
        XCTAssertEqual(result, .consentMissing)               // tout sauté
        XCTAssertTrue(log.calls.isEmpty)
    }

    func testManualServerWithoutConnectionsProbesItsAddress() async {
        let s = PlexServer(id: "m", name: "M", address: URL(string: "https://manual.example:32400")!, isLocal: false)
        let log = ProbeLog()
        let result = await resolver().resolve(server: s, token: "T",
                                              probe: probe(["manual.example": .ok(afterMs: 1)], log: log))
        XCTAssertEqual(result, .resolved(PlexConnection(url: s.address, isLocal: false, isRelay: false)))
    }

    // MARK: - Identité du serveur (D4b)

    func testIdentityMismatchIsClassifiedNotUnauthorized() {
        XCTAssertEqual(PlexProbeFailure.classify(PlexIdentityMismatch()), .identityMismatch)
    }

    func testGatedProbeNeverCallsAuthenticatedProbeOnMismatch() async {
        let log = ProbeLog()
        let gated = PlexConnectionResolver.identityGated(
            expectedServerId: "srv-attendu",
            fetchIdentity: { _ in "autre-serveur" },
            authenticated: { url in log.recordCall(url.host ?? "?") })
        do {
            try await gated(URL(string: "http://192.168.1.5:32400")!)
            XCTFail("devait lever PlexIdentityMismatch")
        } catch {
            XCTAssertTrue(error is PlexIdentityMismatch)
        }
        XCTAssertTrue(log.calls.isEmpty)                 // le jeton n'est JAMAIS parti
    }

    func testGatedProbeTreatsMissingIdentityAsMismatch() async {
        let log = ProbeLog()
        let gated = PlexConnectionResolver.identityGated(
            expectedServerId: "srv", fetchIdentity: { _ in nil },
            authenticated: { url in log.recordCall(url.host ?? "?") })
        do { try await gated(URL(string: "https://a.example")!); XCTFail() }
        catch { XCTAssertTrue(error is PlexIdentityMismatch) }
        XCTAssertTrue(log.calls.isEmpty)
    }

    func testGatedProbeCallsAuthenticatedProbeWhenIdentityMatches() async throws {
        let log = ProbeLog()
        let gated = PlexConnectionResolver.identityGated(
            expectedServerId: "srv", fetchIdentity: { _ in "srv" },
            authenticated: { url in log.recordCall(url.host ?? "?") })
        try await gated(URL(string: "https://a.example")!)
        XCTAssertEqual(log.calls, ["a.example"])
    }

    func testGatedProbeLetsIdentityTransportErrorsThrough() async {
        let gated = PlexConnectionResolver.identityGated(
            expectedServerId: "srv", fetchIdentity: { _ in throw URLError(.timedOut) },
            authenticated: { _ in XCTFail("ne doit pas être appelée") })
        do { try await gated(URL(string: "https://a.example")!); XCTFail() }
        catch { XCTAssertEqual(PlexProbeFailure.classify(error), .timeout) }
    }

    func testMismatchedHostIsDiscardedAndOtherConnectionResolves() async {
        let lan = conn("lan.example", scheme: "http", local: true), r = conn("relay.example", relay: true)
        let srv = server([lan, r])
        let log = ProbeLog()
        let gated = PlexConnectionResolver.identityGated(
            expectedServerId: srv.id,
            fetchIdentity: { url in url.host == "lan.example" ? "parasite" : srv.id },
            authenticated: { url in log.recordCall(url.host ?? "?") })
        let result = await resolver(consent: makeConsent(granting: ["lan.example"]))
            .resolve(server: srv, token: "T", probe: gated)
        XCTAssertEqual(result, .resolved(r))
        XCTAssertEqual(log.calls, ["relay.example"])     // jeton jamais vers l'hôte parasite
    }

    func testMachineIdentifierParsing() {
        func parse(_ s: String) -> String? {
            PlexConnectionResolver.machineIdentifier(fromIdentityData: Data(s.utf8))
        }
        XCTAssertEqual(parse(#"{"MediaContainer":{"machineIdentifier":"abc123","version":"1"}}"#), "abc123")
        XCTAssertNil(parse(#"{"MediaContainer":{}}"#))
        XCTAssertNil(parse(#"{"MediaContainer":{"machineIdentifier":""}}"#))
        XCTAssertNil(parse("<html>"))
        XCTAssertNil(PlexConnectionResolver.machineIdentifier(fromIdentityData: Data(repeating: 0x20, count: 70_000)))
    }

    // MARK: - Annulation

    func testCallerCancellationCancelsProbesAndReturns() async {
        let log = ProbeLog()
        let res = resolver(timeout: 30)
        let srv = server([conn("a.example"), conn("b.example", relay: true)])
        let p = probe([:], log: log)               // tout « hang »
        let task = Task { await res.resolve(server: srv, token: "T", probe: p) }
        try? await Task.sleep(for: .milliseconds(150))
        task.cancel()
        _ = await task.value
        XCTAssertEqual(Set(log.cancels), ["a.example", "b.example"])
    }
}
