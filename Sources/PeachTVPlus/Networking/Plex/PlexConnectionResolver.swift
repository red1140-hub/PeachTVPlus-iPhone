import Foundation

// Résolution de la connexion d'un serveur Plex parmi ses candidates (locale / directe / relais).
//
// Deux couches STRICTEMENT séparées :
//  1. `PlexConnectionPlan`      : décision PURE (aucune I/O, aucune horloge : le temps est passé en
//                                 paramètre) → testable par une table de scénarios.
//  2. `PlexConnectionResolver`  : exécuteur I/O (TaskGroup, sonde injectable, consentement HTTP, annulation).
//
// Aucune URL, aucun nom de serveur, aucun jeton n'est journalisé ici.

// MARK: - Vocabulaire

/// Échec d'une sonde (classé, sans URL ni message serveur).
enum PlexProbeFailure: Equatable, Sendable {
    case unauthorized           // 401 : jeton invalide → stoppe tout
    case denied(Int)            // 402 / 403 / 451 : refus d'accès (mémorisé, prime sur un simple timeout)
    case timeout
    case unreachable
    case skipped                // non sondée : http sans consentement, relais non https, schéma inconnu

    /// Classe une erreur levée par une sonde. `nil` = annulation (ne compte PAS comme un échec).
    static func classify(_ error: Error) -> PlexProbeFailure? {
        if error is CancellationError { return nil }
        if let plex = error as? PlexError {
            switch plex {
            case .tokenExpired:             return .unauthorized
            case .accessDenied(let code):   return .denied(code)
            case .http(let code):
                switch PlexError.fromServerStatus(code) {
                case .some(.tokenExpired):              return .unauthorized
                case .some(.accessDenied(let denied)):  return .denied(denied)
                default:                                return .unreachable
                }
            case .invalidResponse, .transport, .decoding:
                return .unreachable
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled: return nil
            case .timedOut:  return .timeout
            default:         return .unreachable
            }
        }
        return .unreachable
    }
}

enum PlexProbeResult: Equatable, Sendable {
    case success
    case failure(PlexProbeFailure)
}

/// Issue finale de la résolution.
enum PlexConnectionResolution: Equatable, Sendable {
    case resolved(PlexConnection)
    case unauthorized               // 401 : « Corriger » le jeton
    case accessDenied(Int)          // 402 / 403 / 451 : abonnement / accès (≠ jeton)
    case localOnly                  // toutes les candidates sont locales et aucune ne répond
    case consentMissing             // toutes les candidates sautées (http sans consentement)
    case unreachable
}

enum PlexConnectionDecision: Equatable, Sendable {
    /// Rien à décider pour l'instant. `deadline` (secondes, même échelle que `now`) = prochain instant où
    /// il faut ré-évaluer faute d'événement (fin d'une grâce) ; `nil` = attendre seulement les sondes.
    case wait(deadline: TimeInterval?)
    case resolved(PlexConnection)
    case failed(PlexConnectionResolution)
}

// MARK: - Plan pur

/// Règle de décision (portée d'Android `connect()`, + préférence iOS locale > directe > relais) :
/// - la 1re connexion **directe** qui répond gagne ;
/// - une réponse **relais** est gardée `relayGrace` (1,5 s) pour laisser passer une directe ; si toutes les
///   directes ont échoué, le relais est pris tout de suite ;
/// - une directe **distante** qui répond alors qu'une **locale** est encore en cours attend au plus
///   `localGrace` (0,4 s) : le réseau local gagne s'il est joignable ;
/// - **401 stoppe tout** (sauf si une réponse positive est déjà acquise : elle prouve que le jeton marche) ;
/// - **402/403/451 mémorisé** : à l'épuisement, il prime sur un simple timeout / injoignable ;
/// - timeout par sonde : `probeTimeout` (8 s), appliqué par l'exécuteur.
///
/// Aucun état partagé : valeur pure, `mutating` séquentiel. Le temps `now` est fourni par l'appelant.
struct PlexConnectionPlan: Sendable {
    static let probeTimeout: TimeInterval = 8
    static let relayGrace: TimeInterval = 1.5
    static let localGrace: TimeInterval = 0.4

    private enum EntryState: Equatable, Sendable {
        case pending
        case success(at: TimeInterval)
        case failed(PlexProbeFailure)
    }

    private struct Entry: Sendable {
        let connection: PlexConnection
        var state: EntryState = .pending
        /// 0 locale directe, 1 directe distante, 2 relais.
        var rank: Int { connection.isRelay ? 2 : (connection.isLocal ? 0 : 1) }
    }

    private var entries: [Entry]
    private let relayGrace: TimeInterval
    private let localGrace: TimeInterval
    private var settled: PlexConnectionDecision?

    init(connections: [PlexConnection],
         relayGrace: TimeInterval = PlexConnectionPlan.relayGrace,
         localGrace: TimeInterval = PlexConnectionPlan.localGrace) {
        self.entries = connections.map { Entry(connection: $0) }
        self.relayGrace = relayGrace
        self.localGrace = localGrace
    }

    var count: Int { entries.count }

    /// Premier état (avant toute sonde) : gère la liste vide / entièrement sautée via `record(.skipped…)`.
    mutating func start(at now: TimeInterval = 0) -> PlexConnectionDecision {
        evaluate(at: now)
    }

    /// Enregistre l'issue d'une sonde (indice dans la liste fournie à `init`) et re-décide.
    /// Un indice hors bornes ou déjà tranché est ignoré (idempotent).
    mutating func record(_ result: PlexProbeResult, forCandidate index: Int,
                         at now: TimeInterval) -> PlexConnectionDecision {
        if settled == nil, entries.indices.contains(index), entries[index].state == .pending {
            switch result {
            case .success:           entries[index].state = .success(at: now)
            case .failure(let why):  entries[index].state = .failed(why)
            }
        }
        return evaluate(at: now)
    }

    /// Ré-évalue sans nouvel événement (fin de grâce atteinte).
    mutating func evaluate(at now: TimeInterval) -> PlexConnectionDecision {
        if let settled { return settled }
        let decision = decide(at: now)
        switch decision {
        case .wait: break
        case .resolved, .failed: settled = decision
        }
        return decision
    }

    // MARK: - Interne

    private func decide(at now: TimeInterval) -> PlexConnectionDecision {
        // Meilleure réponse positive : rang le plus bas, puis la plus ancienne.
        var best: (index: Int, at: TimeInterval)?
        for (i, e) in entries.enumerated() {
            guard case .success(let at) = e.state else { continue }
            if let b = best {
                let rb = entries[b.index].rank
                if e.rank < rb || (e.rank == rb && at < b.at) { best = (i, at) }
            } else {
                best = (i, at)
            }
        }

        if let best {
            let bestRank = entries[best.index].rank
            let betterPending = entries.contains { $0.state == .pending && $0.rank < bestRank }
            if !betterPending { return .resolved(entries[best.index].connection) }
            let grace = bestRank == 2 ? relayGrace : localGrace
            let deadline = best.at + grace
            if now >= deadline { return .resolved(entries[best.index].connection) }
            return .wait(deadline: deadline)
        }

        // Aucune réponse positive.
        let failures: [PlexProbeFailure] = entries.compactMap {
            if case .failed(let why) = $0.state { return why } else { return nil }
        }
        if failures.contains(.unauthorized) { return .failed(.unauthorized) }     // 401 stoppe tout

        let stillPending = entries.contains { $0.state == .pending }
        if stillPending { return .wait(deadline: nil) }

        // Tout est tranché, personne n'a répondu.
        for why in failures {
            if case .denied(let code) = why { return .failed(.accessDenied(code)) }   // prime sur timeout
        }
        if entries.isEmpty { return .failed(.unreachable) }
        if failures.allSatisfy({ $0 == .skipped }) { return .failed(.consentMissing) }
        if entries.allSatisfy({ !$0.connection.isRelay && $0.connection.isLocal }) { return .failed(.localOnly) }
        return .failed(.unreachable)
    }
}

// MARK: - Exécuteur I/O

/// Sonde d'une connexion : lève une erreur (de préférence `PlexError` / `URLError`) si elle ne répond pas.
/// DOIT honorer l'annulation coopérative (comme `URLSession.data`) : l'exécuteur annule les sondes restantes
/// dès que la gagnante est connue et attend leur fin.
typealias PlexConnectionProbe = @Sendable (URL) async throws -> Void

struct PlexConnectionResolver: Sendable {
    let consent: CleartextConsent
    let clientId: String
    let session: URLSession
    let probeTimeout: TimeInterval
    let relayGrace: TimeInterval
    let localGrace: TimeInterval

    init(consent: CleartextConsent = CleartextConsent(),
         clientId: String = PlexClientIdentifier.current,
         session: URLSession = PlexSession.uncached,
         probeTimeout: TimeInterval = PlexConnectionPlan.probeTimeout,
         relayGrace: TimeInterval = PlexConnectionPlan.relayGrace,
         localGrace: TimeInterval = PlexConnectionPlan.localGrace) {
        self.consent = consent
        self.clientId = clientId
        self.session = session
        self.probeTimeout = probeTimeout
        self.relayGrace = relayGrace
        self.localGrace = localGrace
    }

    private enum ProbeOutcome: Sendable {
        case success
        case failure(PlexProbeFailure)
        case cancelled
    }

    private enum Event: Sendable {
        case probe(Int, ProbeOutcome)
        case tick
    }

    /// Candidates à sonder : la liste du serveur (ou, à défaut, son adresse seule — serveur manuel).
    static func candidates(for server: PlexServer) -> [PlexConnection] {
        server.connections.isEmpty
            ? [PlexConnection(url: server.address, isLocal: server.isLocal, isRelay: false)]
            : server.connections
    }

    /// Une connexion est « sondable » si : http(s) ; relais ⇒ https ; http ⇒ consentement actuel pour
    /// l'hôte. Sinon elle est SAUTÉE (jamais de requête en clair, jamais de demande de consentement ici).
    func isProbeable(_ connection: PlexConnection) -> Bool {
        guard PlexConnection.endpointKey(connection.url) != nil else { return false }
        if connection.isRelay, connection.url.scheme?.lowercased() != "https" { return false }
        return consent.maySendCredentials(to: connection.url)
    }

    /// Sonde les candidates EN PARALLÈLE et retient la gagnante selon `PlexConnectionPlan`.
    /// - `probe` : injectable (tests sans réseau). `nil` ⇒ sonde réelle `GET /library/sections` avec `token`
    ///   en **en-tête** (jamais en query), garde de redirection, consentement revérifié.
    /// - Le consentement HTTP est vérifié ICI avant toute sonde (même injectée).
    /// - Ne lève jamais : toute issue est une `PlexConnectionResolution`. Si la tâche appelante est annulée,
    ///   le résultat est sans valeur (l'appelant doit tester `Task.isCancelled`).
    func resolve(server: PlexServer, token: String,
                 probe: PlexConnectionProbe? = nil) async -> PlexConnectionResolution {
        let candidates = Self.candidates(for: server)
        let runProbe = probe ?? Self.networkProbe(token: token, clientId: clientId,
                                                  session: session, consent: consent,
                                                  timeout: probeTimeout)
        var plan = PlexConnectionPlan(connections: candidates, relayGrace: relayGrace, localGrace: localGrace)
        let timeout = probeTimeout

        let clock = ContinuousClock()
        let start = clock.now
        func now() -> TimeInterval {
            let c = start.duration(to: clock.now).components
            return Double(c.seconds) + Double(c.attoseconds) / 1_000_000_000_000_000_000
        }

        return await withTaskGroup(of: Event.self, returning: PlexConnectionResolution.self) { group in
            var decision = plan.start(at: 0)
            for (index, connection) in candidates.enumerated() {
                if isProbeable(connection) {
                    let url = connection.url
                    group.addTask {
                        let outcome = await Self.run(url: url, probe: runProbe, timeout: timeout)
                        return Event.probe(index, outcome)
                    }
                } else {
                    decision = plan.record(.failure(.skipped), forCandidate: index, at: now())
                }
            }

            var scheduledTick: TimeInterval?
            func finish(_ decision: PlexConnectionDecision) -> PlexConnectionResolution? {
                switch decision {
                case .resolved(let connection): return .resolved(connection)
                case .failed(let resolution):   return resolution
                case .wait:                     return nil
                }
            }

            while true {
                if let done = finish(decision) {
                    group.cancelAll()           // annule les sondes restantes (la gagnante est connue)
                    return done
                }
                if Task.isCancelled {
                    group.cancelAll()
                    return .unreachable
                }
                if case .wait(let deadline?) = decision, scheduledTick != deadline {
                    scheduledTick = deadline
                    let delay = max(0, deadline - now())
                    group.addTask {
                        try? await Task.sleep(for: .seconds(delay))
                        return Event.tick
                    }
                }
                guard let event = await group.next() else {
                    // Plus aucun événement possible et pas de décision : ne devrait pas arriver.
                    return .unreachable
                }
                switch event {
                case .tick:
                    scheduledTick = nil         // permet de reprogrammer si l'échéance n'est pas tout à fait atteinte
                    decision = plan.evaluate(at: now())
                case .probe(let index, let outcome):
                    switch outcome {
                    case .success:
                        decision = plan.record(.success, forCandidate: index, at: now())
                    case .failure(let why):
                        decision = plan.record(.failure(why), forCandidate: index, at: now())
                    case .cancelled:
                        break                   // une annulation n'est PAS un échec
                    }
                }
            }
        }
    }

    // MARK: - Sondes

    /// Course sonde / délai : le délai gagne ⇒ `.timeout`. Annule la perdante.
    private static func run(url: URL, probe: @escaping PlexConnectionProbe,
                            timeout: TimeInterval) async -> ProbeOutcome {
        await withTaskGroup(of: ProbeOutcome.self) { group in
            group.addTask {
                do {
                    try await probe(url)
                    return .success
                } catch {
                    if let why = PlexProbeFailure.classify(error) { return .failure(why) }
                    return .cancelled
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(timeout))
                    return .failure(.timeout)
                } catch {
                    return .cancelled
                }
            }
            let first = await group.next() ?? .cancelled
            group.cancelAll()
            return first
        }
    }

    /// Sonde réelle : `GET <base>/library/sections`, jeton en en-tête. Le consentement HTTP est revérifié à
    /// l'envoi ; les redirections suivent `PlexRedirectGuard` (même hôte/port, pas de downgrade).
    /// Aucun log d'URL / de jeton ; seul un code HTTP peut être journalisé.
    static func networkProbe(token: String, clientId: String, session: URLSession,
                             consent: CleartextConsent, timeout: TimeInterval) -> PlexConnectionProbe {
        { base in
            guard consent.maySendCredentials(to: base),
                  var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
                throw PlexError.transport("connexion non chiffrée non autorisée")
            }
            let prefix = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
            components.path = prefix + "/library/sections"
            components.query = nil
            guard let url = components.url else { throw PlexError.invalidResponse }

            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
            request.setValue(clientId, forHTTPHeaderField: "X-Plex-Client-Identifier")

            // URLError (timeout, annulation…) remonte tel quel : classé par `PlexProbeFailure.classify`.
            let (_, response) = try await session.data(for: request, delegate: PlexRedirectGuard())
            guard let http = response as? HTTPURLResponse else { throw PlexError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else {
                RedactingLogger.debug("Plex sonde: statut HTTP \(http.statusCode)")
                throw PlexError.fromServerStatus(http.statusCode) ?? PlexError.http(http.statusCode)
            }
        }
    }
}
