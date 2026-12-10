import Foundation

// Recherche Plex multi-serveurs (lot D3). Logique PURE et testable : fenêtre glissante de 3 requêtes,
// timeout par serveur, agrégation progressive, tri par nom de serveur, comptage des échecs. Aucune I/O
// propre : les « sources » (une par serveur) sont injectées — le jeton de chaque serveur ne vit que dans
// SA source (construite par `PlexActiveAccessFactory.makeProvider`).

/// Résultat brut d'une requête `hubs/search` sur un serveur.
struct PlexSearchHits: Equatable, Sendable {
    let movies: [PlexItem]
    let shows: [PlexItem]
    static let empty = PlexSearchHits(movies: [], shows: [])
}

/// Un serveur interrogeable : identité + source de recherche.
struct PlexSearchEntry: Sendable {
    let serverId: String
    let serverName: String
    let source: PlexSearchSource
}

/// Échec d'un serveur. `tokenExpired` (401) ≠ tout le reste (injoignable, lent, `accessDenied` 402/403/451…) :
/// seul le premier propose « Corriger ».
struct PlexSearchFailure: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case tokenExpired, other }
    let kind: Kind
    /// Message français sûr (jamais d'URL ni de jeton).
    let message: String

    static func classify(_ error: Error) -> PlexSearchFailure {
        switch error {
        case PlexError.tokenExpired:
            return PlexSearchFailure(kind: .tokenExpired, message: PlexError.tokenExpired.frenchMessage)
        case let plexError as PlexError:
            // `accessDenied` (402/403/451) tombe ici volontairement : « n'a pas répondu », jamais « Corriger ».
            return PlexSearchFailure(kind: .other, message: plexError.frenchMessage)
        default:
            return PlexSearchFailure(kind: .other, message: String(localized: "Recherche Plex indisponible."))
        }
    }

    static var timeout: PlexSearchFailure {
        PlexSearchFailure(kind: .other, message: String(localized: "Recherche Plex indisponible."))
    }
}

/// Réponse (ou échec) d'un serveur.
struct PlexServerOutcome: Sendable {
    let serverId: String
    let serverName: String
    let result: Result<PlexSearchHits, PlexSearchFailure>
}

// MARK: - État agrégé (pur)

struct PlexMultiSearchState: Equatable {
    struct Section: Equatable, Identifiable {
        let serverId: String
        let serverName: String
        let movies: [PlexItem]
        let shows: [PlexItem]
        var id: String { serverId }
        var rows: [PlexSearchRow] {
            movies.map { PlexSearchRow(serverId: serverId, item: $0) }
                + shows.map { PlexSearchRow(serverId: serverId, item: $0) }
        }
    }

    /// Nombre de serveurs interrogés pour cette requête.
    let total: Int
    /// Sections non vides, triées par nom de serveur.
    private(set) var sections: [Section] = []
    private(set) var okCount = 0
    private(set) var failures: [(serverId: String, serverName: String, failure: PlexSearchFailure)] = []

    init(total: Int) { self.total = total }

    static func == (l: Self, r: Self) -> Bool {
        l.total == r.total && l.sections == r.sections && l.okCount == r.okCount
            && l.failures.map { $0.serverId } == r.failures.map { $0.serverId }
    }

    var answeredCount: Int { okCount + failures.count }
    var isComplete: Bool { answeredCount >= total }
    var failedCount: Int { failures.count }
    /// Échecs « n'a pas répondu » (hors jeton expiré).
    var unreachableCount: Int { failures.filter { $0.failure.kind == .other }.count }
    /// Serveurs dont le jeton est expiré, triés par nom.
    var tokenExpiredServers: [(serverId: String, serverName: String)] {
        failures.filter { $0.failure.kind == .tokenExpired }
            .map { (serverId: $0.serverId, serverName: $0.serverName) }
            .sorted { Self.nameOrder($0.serverName, $0.serverId, $1.serverName, $1.serverId) }
    }
    var allTokenExpired: Bool {
        total > 0 && failures.count == total && failures.allSatisfy { $0.failure.kind == .tokenExpired }
    }
    var hasResults: Bool { !sections.isEmpty }

    /// Message d'erreur global quand AUCUN serveur n'a répondu (un seul serveur : son message exact).
    var allFailedMessage: String {
        if total == 1, let f = failures.first { return f.failure.message }
        return String(localized: "Aucun serveur Plex n'a répondu.")
    }

    mutating func record(_ outcome: PlexServerOutcome) {
        switch outcome.result {
        case .success(let hits):
            okCount += 1
            if !hits.movies.isEmpty || !hits.shows.isEmpty {
                sections.append(Section(serverId: outcome.serverId, serverName: outcome.serverName,
                                        movies: hits.movies, shows: hits.shows))
                sections.sort { Self.nameOrder($0.serverName, $0.serverId, $1.serverName, $1.serverId) }
            }
        case .failure(let failure):
            failures.append((outcome.serverId, outcome.serverName, failure))
        }
    }

    /// Alphabétique par nom (insensible à la casse/accents), `id` en départage stable.
    static func nameOrder(_ n1: String, _ id1: String, _ n2: String, _ id2: String) -> Bool {
        switch n1.localizedCaseInsensitiveCompare(n2) {
        case .orderedAscending:  return true
        case .orderedDescending: return false
        case .orderedSame:       return id1 < id2
        }
    }
}

/// Rangée de résultat. Identité SwiftUI = `serverId + ratingKey` (les `ratingKey` ne sont PAS uniques
/// entre serveurs).
struct PlexSearchRow: Identifiable, Equatable {
    let serverId: String
    let item: PlexItem
    var id: String { serverId + "|" + item.ratingKey }
    var isShow: Bool { item.type == .show }
}

// MARK: - Moteur (fenêtre glissante + timeout)

enum PlexMultiServerSearch {
    static let maxConcurrency = 3
    static let serverTimeout: Duration = .seconds(10)

    /// Interroge tous les serveurs, au plus `maxConcurrent` à la fois (fenêtre glissante : dès qu'une requête
    /// finit, la suivante part). `onOutcome` est appelé SÉQUENTIELLEMENT, dès qu'un serveur répond (publication
    /// progressive). Retourne quand tout est fini ou annulé ; en cas d'annulation, aucun appel supplémentaire.
    /// `timeout == nil` : pas de plafond propre (le délai de `URLSession` s'applique).
    static func run(entries: [PlexSearchEntry], query: String,
                    maxConcurrent: Int = maxConcurrency,
                    timeout: Duration? = serverTimeout,
                    onOutcome: @MainActor @Sendable (PlexServerOutcome) -> Void) async {
        guard !entries.isEmpty else { return }
        let window = max(1, maxConcurrent)
        await withTaskGroup(of: PlexServerOutcome?.self) { group in
            var next = 0
            while next < min(window, entries.count) {
                launch(entries[next], query: query, timeout: timeout, in: &group)
                next += 1
            }
            while let finished = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if let outcome = finished { await onOutcome(outcome) }
                if next < entries.count {
                    launch(entries[next], query: query, timeout: timeout, in: &group)
                    next += 1
                }
            }
        }
    }

    private static func launch(_ entry: PlexSearchEntry, query: String, timeout: Duration?,
                               in group: inout TaskGroup<PlexServerOutcome?>) {
        group.addTask {
            let raced = await PlexMultiServerSearch.attempt(entry.source, query: query, timeout: timeout)
            switch raced {
            case .cancelled:
                return nil
            case .hits(let hits):
                return PlexServerOutcome(serverId: entry.serverId, serverName: entry.serverName,
                                         result: .success(hits))
            case .failed(let failure):
                return PlexServerOutcome(serverId: entry.serverId, serverName: entry.serverName,
                                         result: .failure(failure))
            }
        }
    }

    // MARK: Tentative avec timeout

    enum Attempt: Sendable {
        case hits(PlexSearchHits)
        case failed(PlexSearchFailure)
        case cancelled
    }

    /// Course recherche / minuterie. N'attend PAS une source qui ignore l'annulation : au timeout, la
    /// tentative rend `.failed(timeout)` immédiatement (la requête orpheline est annulée et son résultat jeté).
    static func attempt(_ source: PlexSearchSource, query: String, timeout: Duration?) async -> Attempt {
        let race = Race()
        race.add(Task {
            do {
                let found = try await source.search(query)
                race.finish(.hits(PlexSearchHits(movies: found.movies, shows: found.shows)))
            } catch is CancellationError {
                race.finish(.cancelled)
            } catch {
                race.finish(.failed(PlexSearchFailure.classify(error)))
            }
        })
        if let timeout {
            race.add(Task {
                do {
                    try await Task.sleep(for: timeout)
                    race.finish(.failed(PlexSearchFailure.timeout))
                } catch {
                    // minuterie annulée : la course est déjà tranchée (ou le parent annulé).
                }
            })
        }
        return await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            race.finish(.cancelled)
        }
    }

    /// Premier arrivé gagne ; les tâches restantes sont annulées. `@unchecked Sendable` : état protégé
    /// par `lock`.
    private final class Race: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Attempt?
        private var continuation: CheckedContinuation<Attempt, Never>?
        private var tasks: [Task<Void, Never>] = []

        private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

        func add(_ task: Task<Void, Never>) {
            let alreadyDone: Bool = sync { tasks.append(task); return result != nil }
            if alreadyDone { task.cancel() }
        }

        func finish(_ value: Attempt) {
            let taken: (CheckedContinuation<Attempt, Never>?, [Task<Void, Never>])? = sync {
                guard result == nil else { return nil }
                result = value
                let c = continuation
                continuation = nil
                return (c, tasks)
            }
            guard let (c, pending) = taken else { return }
            pending.forEach { $0.cancel() }
            c?.resume(returning: value)
        }

        func wait() async -> Attempt {
            await withCheckedContinuation { (c: CheckedContinuation<Attempt, Never>) in
                let ready: Attempt? = sync {
                    if let r = result { return r }
                    continuation = c
                    return nil
                }
                if let ready { c.resume(returning: ready) }
            }
        }
    }
}
