import SwiftUI

// Recherche globale — volet Plex (Task 15). Additif : la recherche Xtream/locale (`SearchViewModel`,
// FTS5) n'est pas modifiée. Ici, une requête **live** côté serveur (aucun miroir GRDB), débouncée et
// annulable, qui complète les résultats locaux quand ils sont déjà affichés.

// MARK: - Contrats injectables

/// Accès minimal dont la recherche Plex a besoin. `PlexProvider` s'y conforme ; les tests injectent
/// une source factice. Aucune URL produite ici ne doit être journalisée ni persistée (jeton en query).
protocol PlexSearchSource: Sendable {
    func search(_ q: String) async throws -> (movies: [PlexItem], shows: [PlexItem])
}

extension PlexProvider: PlexSearchSource {}

/// Ce que `SearchView` reçoit quand un serveur Plex est actif (câblage `AppContainer` : Task 16).
/// `nil` = aucun serveur actif → aucune section Plex, comportement inchangé.
struct PlexSearchAccess {
    let search: PlexSearchSource
    /// Source des fiches ouvertes depuis un résultat (film / série).
    let detail: PlexSeriesSource
    let store: PlexCredentialStore?
    let server: PlexServer?

    init(search: PlexSearchSource, detail: PlexSeriesSource,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.search = search
        self.detail = detail
        self.store = store
        self.server = server
    }

    /// `PlexProvider` est à la fois la source de recherche et celle des fiches.
    init(provider: PlexProvider, store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.init(search: provider, detail: provider, store: store, server: server)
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
    @Published private(set) var plexMovieResults: [PlexItem] = []
    @Published private(set) var plexSeriesResults: [PlexItem] = []
    @Published private(set) var phase: PlexSearchPhase = .idle

    /// `nil` = aucun serveur Plex actif : `update(query:)` ne fait strictement rien.
    private let source: PlexSearchSource?
    private let debounce: Duration
    private var task: Task<Void, Never>?
    /// Jeton de génération : une réponse obsolète (requête remplacée) est ignorée même si le
    /// transport n'a pas honoré l'annulation.
    private var generation = 0

    static let minimumQueryLength = 2

    init(source: PlexSearchSource?, debounce: Duration = .milliseconds(350)) {
        self.source = source
        self.debounce = debounce
    }

    var isEnabled: Bool { source != nil }

    var hasResults: Bool { !plexMovieResults.isEmpty || !plexSeriesResults.isEmpty }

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

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let source, q.count >= Self.minimumQueryLength else {
            reset()
            return
        }
        phase = .loading   // les résultats précédents restent affichés jusqu'à la réponse
        let delay = debounce
        task = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                let result = try await source.search(q)
                guard !Task.isCancelled else { return }
                self?.apply(result, generation: gen)
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error, generation: gen)
            }
        }
    }

    /// Attend la fin de la requête planifiée (tests).
    func settle() async {
        await task?.value
    }

    private func reset() {
        plexMovieResults = []
        plexSeriesResults = []
        phase = .idle
    }

    private func apply(_ result: (movies: [PlexItem], shows: [PlexItem]), generation gen: Int) {
        guard gen == generation else { return }
        plexMovieResults = result.movies
        plexSeriesResults = result.shows
        phase = .loaded
    }

    /// Les résultats locaux ne sont jamais touchés (ils vivent dans `SearchViewModel`) ; ici on vide
    /// seulement la section Plex et on la passe en erreur discrète.
    private func fail(_ error: Error, generation gen: Int) {
        guard gen == generation else { return }
        if error is CancellationError { return }
        plexMovieResults = []
        plexSeriesResults = []
        switch error {
        case PlexError.tokenExpired:
            phase = .tokenExpired
        case let plexError as PlexError:
            phase = .error(plexError.frenchMessage)
        default:
            phase = .error(String(localized: "Recherche Plex indisponible."))
        }
    }
}
