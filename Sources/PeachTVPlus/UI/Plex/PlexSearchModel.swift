import SwiftUI

// Recherche globale — volet Plex (Task 15, étendu multi-serveurs au lot D3). Additif : la recherche
// Xtream/locale (`SearchViewModel`, FTS5) n'est pas modifiée. Ici, une requête **live** côté serveur(s)
// (aucun miroir GRDB), débouncée et annulable, qui complète les résultats locaux. La mécanique
// (fenêtre de 3, timeout, agrégation, tri) vit dans `PlexMultiServerSearch.swift`.

// MARK: - Contrats injectables

/// Accès minimal dont la recherche Plex a besoin. `PlexProvider` s'y conforme ; les tests injectent
/// une source factice. Aucune URL produite ici ne doit être journalisée ni persistée (jeton en query).
protocol PlexSearchSource: Sendable {
    func search(_ q: String) async throws -> (movies: [PlexItem], shows: [PlexItem])
}

extension PlexProvider: PlexSearchSource {}

/// Un serveur Plex interrogeable depuis la recherche : sa source de recherche ET celle des fiches ouvertes
/// depuis un résultat (même provider ⇒ le jeton de ce serveur ne part que vers ce serveur).
struct PlexServerSearchAccess {
    /// Identifiant de repli quand aucun `PlexServer` n'est fourni (tests / ancien init à 1 serveur).
    static let fallbackId = "plex"

    let server: PlexServer?
    let search: PlexSearchSource
    /// Source des fiches ouvertes depuis un résultat (film / série).
    let detail: PlexSeriesSource

    var serverId: String { server?.id ?? Self.fallbackId }
    var serverName: String { server?.name ?? String(localized: "Plex") }

    var entry: PlexSearchEntry {
        PlexSearchEntry(serverId: serverId, serverName: serverName, source: search)
    }
}

/// Ce que `SearchView` reçoit quand au moins un serveur Plex est enregistré avec un jeton (câblage
/// `AppContainer`). `nil` = aucun serveur → aucune section Plex, comportement inchangé.
struct PlexSearchAccess {
    let servers: [PlexServerSearchAccess]
    let store: PlexCredentialStore?

    init(servers: [PlexServerSearchAccess], store: PlexCredentialStore? = nil) {
        self.servers = servers
        self.store = store
    }

    /// Rétro-compatible : un seul serveur.
    init(search: PlexSearchSource, detail: PlexSeriesSource,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.init(servers: [PlexServerSearchAccess(server: server, search: search, detail: detail)],
                  store: store)
    }

    /// `PlexProvider` est à la fois la source de recherche et celle des fiches.
    init(provider: PlexProvider, store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.init(search: provider, detail: provider, store: store, server: server)
    }

    var entries: [PlexSearchEntry] { servers.map(\.entry) }
    var isMultiServer: Bool { servers.count >= 2 }

    func server(withId id: String) -> PlexServerSearchAccess? {
        servers.first { $0.serverId == id }
    }
}

enum PlexSearchPhase: Equatable {
    case idle                // pas de requête (ou requête trop courte)
    case loading
    case loaded
    case tokenExpired        // distinct de `error` : l'UI propose de corriger le jeton
    case error(String)
}

// MARK: - View model

@MainActor
final class PlexSearchViewModel: ObservableObject {
    /// Résultats par serveur (sections non vides, triées par nom de serveur) + compteurs d'échecs.
    @Published private(set) var state: PlexMultiSearchState
    @Published private(set) var phase: PlexSearchPhase = .idle

    private let entries: [PlexSearchEntry]
    private let debounce: Duration
    private let serverTimeout: Duration
    private let maxConcurrent: Int
    private var task: Task<Void, Never>?
    /// Accumulateur de la requête en cours (remplace `state` au fil des réponses).
    private var building: PlexMultiSearchState?
    /// Jeton de génération : une réponse obsolète (requête remplacée) est ignorée même si le
    /// transport n'a pas honoré l'annulation.
    private var generation = 0

    static let minimumQueryLength = 2

    /// Multi-serveurs. Le plafond de 10 s ne s'applique qu'à partir de 2 serveurs : avec un seul, l'écran
    /// reste strictement celui d'avant (délai de `URLSession` seulement).
    init(entries: [PlexSearchEntry], debounce: Duration = .milliseconds(350),
         serverTimeout: Duration = PlexMultiServerSearch.serverTimeout,
         maxConcurrent: Int = PlexMultiServerSearch.maxConcurrency) {
        self.entries = entries
        self.debounce = debounce
        self.serverTimeout = serverTimeout
        self.maxConcurrent = maxConcurrent
        self.state = PlexMultiSearchState(total: entries.count)
    }

    /// Un seul serveur (ou aucun si `nil`) — comportement historique.
    convenience init(source: PlexSearchSource?, debounce: Duration = .milliseconds(350)) {
        var list: [PlexSearchEntry] = []
        if let source {
            list.append(PlexSearchEntry(serverId: PlexServerSearchAccess.fallbackId,
                                        serverName: String(localized: "Plex"), source: source))
        }
        self.init(entries: list, debounce: debounce)
    }

    var isEnabled: Bool { !entries.isEmpty }
    var isMultiServer: Bool { entries.count >= 2 }

    /// Films / séries à plat (écran à un seul serveur : sections « Plex · Films » / « Plex · Séries »).
    var plexMovieResults: [PlexItem] { state.sections.flatMap(\.movies) }
    var plexSeriesResults: [PlexItem] { state.sections.flatMap(\.shows) }

    var hasResults: Bool { state.hasResults }
    /// Serveurs en échec (tous types confondus).
    var failedCount: Int { state.failedCount }

    /// Vrai s'il y a quelque chose à montrer dans la zone Plex (résultats, chargement ou erreur).
    /// Sert à ne pas afficher « Aucun résultat » tant que Plex n'a pas répondu.
    var hasVisibleContent: Bool {
        if hasResults { return true }
        switch phase {
        case .loading, .tokenExpired, .error: return true
        case .idle, .loaded:                  return false
        }
    }

    /// À appeler à chaque changement de requête. Annule la requête Plex en cours, puis (si la requête
    /// fait au moins 2 caractères) en planifie une nouvelle après le délai de débounce.
    func update(query: String) {
        task?.cancel()
        task = nil
        generation += 1
        let gen = generation
        building = nil

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entries.isEmpty, q.count >= Self.minimumQueryLength else {
            reset()
            return
        }
        phase = .loading   // les résultats précédents restent affichés jusqu'à la 1re réponse
        building = PlexMultiSearchState(total: entries.count)
        let delay = debounce
        let list = entries
        let window = maxConcurrent
        let timeout: Duration? = list.count >= 2 ? serverTimeout : nil
        task = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            await PlexMultiServerSearch.run(entries: list, query: q, maxConcurrent: window,
                                            timeout: timeout) { outcome in
                self?.receive(outcome, generation: gen)
            }
        }
    }

    /// Attend la fin de la requête planifiée (tests).
    func settle() async {
        await task?.value
    }

    private func reset() {
        state = PlexMultiSearchState(total: entries.count)
        building = nil
        phase = .idle
    }

    /// Publication progressive : chaque serveur qui répond met à jour les sections tout de suite.
    private func receive(_ outcome: PlexServerOutcome, generation gen: Int) {
        guard gen == generation, var current = building else { return }
        current.record(outcome)
        if case .failure(let failure) = outcome.result {
            // Jamais d'URL ni de jeton : seulement la nature de l'échec.
            RedactingLogger.error("Recherche Plex: un serveur n'a pas répondu (\(failure.kind == .tokenExpired ? "jeton expiré" : "injoignable, refusé ou lent"))")
        }
        building = current
        state = current
        guard current.isComplete else { return }
        building = nil
        if current.okCount > 0 {
            phase = .loaded
        } else if current.allTokenExpired {
            phase = .tokenExpired
        } else {
            phase = .error(current.allFailedMessage)
        }
    }
}
