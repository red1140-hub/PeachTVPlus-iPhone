import Foundation

/// Synchronise le catalogue distant (API Xtream) vers le cache GRDB local (catégories, chaînes
/// Live, films, séries). Le reste de l'UI lit **toujours** le cache (listes paginées + recherche
/// FTS5), jamais l'API directement — c'est le modèle Android (source de vérité locale).
///
/// Anti-données-fantômes : on capture `playlistEpoch` avant les fetchs et on **abandonne**
/// l'écriture si la liste active a changé entre-temps. Voir `docs/PORT-SPEC.md §4`.
///
/// Concurrence : la classe est `@MainActor` (état publié), mais réseau, décodage, mapping et
/// écriture GRDB s'exécutent dans des tâches **détachées** ; seuls des types `Sendable` (modèles de
/// domaine, `XtreamAPI`, `CatalogStore`) les traversent, et l'état publié ne change que sur le main actor.
@MainActor
final class CatalogSyncService: ObservableObject {

    private let repository: XtreamRepository
    private let catalog: CatalogStore

    @Published private(set) var isSyncing = false
    @Published private(set) var lastSyncedAt: Date?
    /// Message FR de la dernière synchro ratée (prêt à afficher, aucun secret) ; `nil` si la
    /// dernière a réussi. L'UI s'en sert pour montrer la **vraie cause** au lieu d'un vide muet.
    @Published private(set) var lastError: String?

    /// Source M3U (lien) : `nil` dans les tests/contextes sans M3U.
    private let m3u: M3uSource?

    init(repository: XtreamRepository, catalog: CatalogStore, m3u: M3uSource? = nil) {
        self.repository = repository
        self.catalog = catalog
        self.m3u = m3u
    }

    /// Recharge le cache depuis le serveur actif. Sans effet si déjà en cours ou non connecté.
    func sync() async {
        guard !isSyncing, repository.isLoggedIn else { return }
        isSyncing = true
        defer { isSyncing = false }

        let epoch = repository.playlistEpoch

        // Liste M3U active : AUCUN appel Xtream (`player_api`) — sinon l'origine du M3U recevrait
        // 6 requêtes Xtream. Branche dédiée, Direct seulement (pas de films/séries/EPG).
        if repository.isM3uActive {
            await syncM3u(epoch: epoch)
            return
        }

        do {
            // Réseau + décodage JSON + mapping : **hors du main actor** (tâche détachée). Seul le
            // client `XtreamAPI` (struct valeur, `Sendable`) est capturé sur le main actor ; il
            // renvoie des modèles de domaine `Sendable`. Appels séquentiels (ménage le serveur).
            // Toute erreur réseau/HTTP/décodage **remonte ici** au lieu de devenir une liste
            // vide : sans ça, l'UI affichait « Aucune chaîne » sans jamais montrer la cause.
            let api = repository.currentAPI()
            let payload = try await Task.detached(priority: .utility) {
                try await Self.fetchPayload(api: api)
            }.value

            // La source a changé pendant les fetchs → ces données sont périmées, on jette.
            guard epoch == repository.playlistEpoch else { return }

            // On n'écrit le cache **que sur succès complet** du téléchargement : on n'écrase
            // jamais un cache utile par des listes vides issues d'une panne. Écriture par lots,
            // hors du main actor, sur l'unique writer GRDB partagé.
            let store = catalog
            try await Task.detached(priority: .utility) {
                try Self.write(payload, to: store)
            }.value

            // Source changée PENDANT l'écriture : on vient d'écrire des données fantômes → purge.
            guard epoch == repository.playlistEpoch else {
                await discardGhostData()
                return
            }
            lastSyncedAt = Date()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
            RedactingLogger.error("Synchronisation du catalogue échouée — \(error)")
        }
    }

    /// Résultat complet d'un téléchargement Xtream, déjà mappé en modèles de domaine.
    private struct Payload: Sendable {
        var categories: [Category] = []
        var channels: [LiveChannel] = []
        var movies: [Movie] = []
        var series: [Series] = []
    }

    /// Réseau + décodage + mapping, **sans état du main actor** (d'où `nonisolated`).
    /// `api == nil` (aucune liste Xtream active) → charge utile vide, comme avant.
    nonisolated private static func fetchPayload(api: XtreamAPI?) async throws -> Payload {
        guard let api else { return Payload() }
        var out = Payload()
        let liveCats = XtreamMapping.categories(from: try await api.liveCategories(), type: .live)
        let vodCats = XtreamMapping.categories(from: try await api.vodCategories(), type: .vod)
        let seriesCats = XtreamMapping.categories(from: try await api.seriesCategories(), type: .series)
        out.categories = liveCats + vodCats + seriesCats
        out.channels = XtreamMapping.liveChannels(from: try await api.liveStreams(categoryId: nil))
        out.movies = XtreamMapping.movies(from: try await api.movies(categoryId: nil))
        out.series = XtreamMapping.seriesList(from: try await api.seriesList(categoryId: nil))
        return out
    }

    /// Écriture par lots (une transaction / `CatalogStore.syncBatchSize` lignes). Les **catégories
    /// en dernier** : tant que la synchro n'est pas allée au bout, `categories(type:)` reste vide
    /// et l'écran relance la synchro (un kill en plein milieu ne laisse pas un catalogue tronqué
    /// qui paraîtrait complet).
    nonisolated private static func write(_ payload: Payload, to store: CatalogStore) throws {
        try store.saveLiveChannels(payload.channels)
        try store.saveMovies(payload.movies)
        try store.saveSeries(payload.series)
        try store.saveCategories(payload.categories)
    }

    /// Purge hors main des données écrites pour une source qui n'est plus active.
    private func discardGhostData() async {
        do { try await catalog.offMain(priority: .utility) { try $0.clearCatalog() } }
        catch { RedactingLogger.error("Purge des données périmées échouée — \(error)") }
    }

    /// Synchro d'une liste M3U : télécharge (force : pull-to-refresh / 1er chargement), puis
    /// **remplace** le Direct du cache. N'écrit que si la liste active n'a pas changé.
    private func syncM3u(epoch: Int) async {
        guard let m3u else {
            lastError = String(localized: "Source M3U indisponible.")
            return
        }
        do {
            guard let result = try await m3u.refresh(force: true) else { lastError = nil; return }
            guard epoch == repository.playlistEpoch else { return }
            // Écriture (1 transaction : suppression + insertion) hors du main actor.
            let categories = result.categories, channels = result.channels
            try await catalog.offMain(priority: .utility) {
                try $0.replaceLive(categories: categories, channels: channels)
            }
            guard epoch == repository.playlistEpoch else { await discardGhostData(); return }
            lastSyncedAt = Date()
            lastError = nil
        } catch let error as M3uError {
            lastError = error.frenchMessage
            RedactingLogger.m3uError("Synchronisation M3U échouée (\(error))")    // cas énuméré, sans URL
        } catch is CancellationError {
            return          // source changée / tâche annulée : rien à afficher
        } catch {
            lastError = String(localized: "Échec d'enregistrement du catalogue en local.")
            RedactingLogger.m3uError("Synchronisation M3U : écriture du cache échouée")   // jamais l'erreur brute
        }
    }

    /// Traduit une erreur en message FR court et sûr (aucun secret).
    private static func describe(_ error: Error) -> String {
        if let api = error as? APIError { return api.frenchMessage }
        return "Échec d'enregistrement du catalogue en local."
    }
}
