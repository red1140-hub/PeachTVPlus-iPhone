import Foundation
import GRDB

/// Accès au cache catalogue (lectures paginées, recherche FTS, favoris/masquées scopés
/// par `playlistId`, invalidation à la bascule de liste). Un seul écrivain pour `Storage/`.
///
/// API **synchrone** (bloque l'appelant le temps de l'I/O SQLite) : ne pas l'appeler telle quelle
/// depuis le main actor sur un gros catalogue. Les écrans et la synchro passent par
/// `offMain(_:)` (lecture/écriture exécutées hors du main actor, résultat `Sendable` rendu à
/// l'appelant). `writer` reste l'UNIQUE connexion partagée (`AppContainer`) : GRDB sérialise
/// lui-même les accès, ce wrapper n'ouvre aucune seconde connexion.
/// `@unchecked Sendable` : le seul état est `writer`, une file GRDB thread-safe par conception.
struct CatalogStore: @unchecked Sendable {
    let writer: DatabaseWriter

    /// Exécute `work` sur une tâche détachée (hors du main actor) et rend son résultat. N'attrape
    /// aucune erreur : elle remonte à l'appelant (`try await`). Le billet de pagination (génération)
    /// protège des résultats périmés côté appelant — la lecture elle-même n'est pas annulée.
    func offMain<T: Sendable>(priority: TaskPriority = .userInitiated,
                              _ work: @escaping @Sendable (CatalogStore) throws -> T) async throws -> T {
        let store = self
        return try await Task.detached(priority: priority) { try work(store) }.value
    }

    /// Taille d'un lot d'écriture de la synchro : une transaction par lot (pas une de 50 000 lignes),
    /// ce qui garde le verrou d'écriture court et laisse passer les lectures de l'UI entre deux lots.
    static let syncBatchSize = 2_000

    // MARK: - Écriture du catalogue (upsert par lots, 1 transaction)

    func saveCategories(_ categories: [Category]) throws {
        try writer.write { db in
            for c in categories { try CategoryRecord(c).insert(db, onConflict: .replace) }
        }
    }

    func saveLiveChannels(_ channels: [LiveChannel], batchSize: Int = CatalogStore.syncBatchSize) throws {
        for chunk in Self.chunks(channels, size: batchSize) {
            try writer.write { db in
                for c in chunk { try LiveChannelRecord(c).insert(db, onConflict: .replace) }
            }
        }
    }

    /// Découpe en lots consécutifs (`size` ≥ 1). Vide → aucun lot.
    static func chunks<T>(_ array: [T], size: Int) -> [ArraySlice<T>] {
        let n = max(1, size)
        return stride(from: 0, to: array.count, by: n).map { array[$0..<min($0 + n, array.count)] }
    }

    /// Remplace **complètement** le Direct (catégories `live` + chaînes) en UNE transaction —
    /// source M3U (le fichier est la vérité ; une chaîne disparue du M3U ne doit pas survivre).
    /// **Ne touche pas** aux favoris, chaînes masquées, films, séries ni positions. Additif :
    /// aucune migration de schéma. (Les triggers FTS5 suivent les suppressions/insertions.)
    func replaceLive(categories: [Category], channels: [LiveChannel]) throws {
        try writer.write { db in
            _ = try CategoryRecord.filter(Column("contentType") == ContentType.live.rawValue).deleteAll(db)
            _ = try LiveChannelRecord.deleteAll(db)
            for c in categories { try CategoryRecord(c).insert(db, onConflict: .replace) }
            for c in channels { try LiveChannelRecord(c).insert(db, onConflict: .replace) }
        }
    }

    func saveMovies(_ movies: [Movie], batchSize: Int = CatalogStore.syncBatchSize) throws {
        for chunk in Self.chunks(movies, size: batchSize) {
            try writer.write { db in
                for m in chunk { try MovieRecord(m).insert(db, onConflict: .replace) }
            }
        }
    }

    func saveSeries(_ series: [Series], batchSize: Int = CatalogStore.syncBatchSize) throws {
        for chunk in Self.chunks(series, size: batchSize) {
            try writer.write { db in
                for s in chunk { try SeriesRecord(s).insert(db, onConflict: .replace) }
            }
        }
    }

    // MARK: - Lectures paginées

    func categories(type: ContentType) throws -> [Category] {
        try writer.read { db in
            try CategoryRecord
                .filter(Column("contentType") == type.rawValue)
                .order(Column("name"))
                .fetchAll(db)
                .compactMap(\.domain)
        }
    }

    /// Tri `name` puis `rowid` : ordre **total** (noms identiques) → des pages `offset/limit`
    /// consécutives ne dupliquent ni n'omettent jamais une ligne.
    func liveChannels(categoryId: String? = nil, limit: Int = 100, offset: Int = 0) throws -> [LiveChannel] {
        try writer.read { db in
            var request = LiveChannelRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.order(Column("name"), Column.rowID).limit(limit, offset: offset).fetchAll(db).map(\.domain)
        }
    }

    /// Chaînes par identifiants (résolution des chaînes masquées sans borne de catégorie ni
    /// limite arbitraire : une chaîne cachée au-delà du rang 5000 était sinon « perdue »).
    /// Découpé en lots de 500 pour rester sous la limite de variables liées de SQLite.
    /// ⚠️ La colonne de `LiveChannelRecord` est `streamId` (l'`id` du domaine en provient).
    func liveChannels(ids: [String]) throws -> [LiveChannel] {
        guard !ids.isEmpty else { return [] }
        return try writer.read { db in
            var out: [LiveChannel] = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                out += try LiveChannelRecord
                    .filter(chunk.contains(Column("streamId")))
                    .fetchAll(db)
                    .map(\.domain)
            }
            return out
        }
    }

    func movies(categoryId: String? = nil, limit: Int = 100, offset: Int = 0) throws -> [Movie] {
        try writer.read { db in
            var request = MovieRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.order(Column("name"), Column.rowID).limit(limit, offset: offset).fetchAll(db).map(\.domain)
        }
    }

    func series(categoryId: String? = nil, limit: Int = 100, offset: Int = 0) throws -> [Series] {
        try writer.read { db in
            var request = SeriesRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.order(Column("name"), Column.rowID).limit(limit, offset: offset).fetchAll(db).map(\.domain)
        }
    }

    // MARK: - Comptes (compteur « n résultats » des écrans paginés)

    func liveChannelCount(categoryId: String? = nil) throws -> Int {
        try writer.read { db in
            var request = LiveChannelRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.fetchCount(db)
        }
    }

    func movieCount(categoryId: String? = nil) throws -> Int {
        try writer.read { db in
            var request = MovieRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.fetchCount(db)
        }
    }

    func seriesCount(categoryId: String? = nil) throws -> Int {
        try writer.read { db in
            var request = SeriesRecord.all()
            if let categoryId { request = request.filter(Column("categoryId") == categoryId) }
            return try request.fetchCount(db)
        }
    }

    // MARK: - Recherche FTS5 (par titre ; jamais un filtre mémoire)

    // Les tables FTS5 (`*_ft`) sont **séparées** et synchronisées avec les tables de contenu
    // (partage du `rowid` via triggers). On interroge donc la table FTS en MATCH puis on joint
    // la table de contenu par `rowid` — on NE peut PAS faire `MovieRecord.matching(...)` sur la
    // table `movies` (non-FTS) : SQLite rejette alors le MATCH et la recherche renvoyait vide.

    /// Longueur max de la saisie de recherche (alignée Android : `trim().take(100)`).
    static let maxSearchQueryLength = 100
    /// Plafond de résultats par section (aligné Android : `LIMIT 200`).
    static let searchResultLimit = 200

    /// Construit le motif FTS5 d'une saisie : trim, borne à 100 caractères, puis **chaque mot devient
    /// un préfixe** (« star wa » → `"star"* "wa"*`), reliés par ET logique, ordre indifférent.
    /// Construit par l'API GRDB (jamais concaténé à la main : guillemets, `-`, `*`, `:` neutralisés).
    /// `nil` si la saisie est vide ou sans aucun mot (ponctuation seule) → résultat vide.
    /// Accents/casse : le tokenizer `unicode61` les ignore (« rene » trouve « René »).
    /// Déviation assumée vs Android : préfixe de mot, pas sous-chaîne (« tar » ne trouve pas « Star »).
    static func searchPattern(_ raw: String) -> FTS5Pattern? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return FTS5Pattern(matchingAllPrefixesIn: String(trimmed.prefix(maxSearchQueryLength)))
    }

    func searchLiveChannels(_ query: String, limit: Int = CatalogStore.searchResultLimit, offset: Int = 0) throws -> [LiveChannel] {
        guard let pattern = Self.searchPattern(query) else { return [] }
        return try writer.read { db in
            try LiveChannelRecord.fetchAll(db, sql: """
                SELECT live_channels.* FROM live_channels
                JOIN live_channels_ft ON live_channels_ft.rowid = live_channels.rowid
                WHERE live_channels_ft MATCH ?
                ORDER BY live_channels.name
                LIMIT ? OFFSET ?
                """, arguments: [pattern, limit, offset]).map(\.domain)
        }
    }

    func searchMovies(_ query: String, limit: Int = CatalogStore.searchResultLimit, offset: Int = 0) throws -> [Movie] {
        guard let pattern = Self.searchPattern(query) else { return [] }
        return try writer.read { db in
            try MovieRecord.fetchAll(db, sql: """
                SELECT movies.* FROM movies
                JOIN movies_ft ON movies_ft.rowid = movies.rowid
                WHERE movies_ft MATCH ?
                ORDER BY movies.name
                LIMIT ? OFFSET ?
                """, arguments: [pattern, limit, offset]).map(\.domain)
        }
    }

    func searchSeries(_ query: String, limit: Int = CatalogStore.searchResultLimit, offset: Int = 0) throws -> [Series] {
        guard let pattern = Self.searchPattern(query) else { return [] }
        return try writer.read { db in
            try SeriesRecord.fetchAll(db, sql: """
                SELECT series.* FROM series
                JOIN series_ft ON series_ft.rowid = series.rowid
                WHERE series_ft MATCH ?
                ORDER BY series.name
                LIMIT ? OFFSET ?
                """, arguments: [pattern, limit, offset]).map(\.domain)
        }
    }

    // MARK: - Invalidation du cache (bascule de liste / epoch)

    /// Vide **uniquement** le cache catalogue (catégories, chaînes, films, séries, positions,
    /// index acteurs). **Conserve** favoris et chaînes masquées (scopés `playlistId`).
    /// Appelé à chaque changement de source active. Les triggers FTS5 se mettent à jour seuls.
    func clearCatalog() throws {
        try writer.write { db in
            _ = try CategoryRecord.deleteAll(db)
            _ = try LiveChannelRecord.deleteAll(db)
            _ = try MovieRecord.deleteAll(db)
            _ = try SeriesRecord.deleteAll(db)
            _ = try PlaybackPositionRecord.deleteAll(db)
            _ = try CastIndexRecord.deleteAll(db)
        }
    }

    // MARK: - Favoris (scopés par `playlistId`)

    func addFavorite(playlistId: String, contentType: ContentType, itemId: String,
                     name: String?, posterURL: String?, at date: Date = Date()) throws {
        let record = FavoriteRecord(playlistId: playlistId, contentType: contentType.rawValue,
                                    itemId: itemId, name: name, posterURL: posterURL,
                                    addedAt: date.timeIntervalSince1970, sortOrder: 0)
        // `.replace` remet sortOrder à 0 : un favori (ré)ajouté revient en tête (parité Android).
        try writer.write { db in try record.insert(db, onConflict: .replace) }
    }

    /// Réécrit le rang **dense 1..n** des favoris donnés, en UNE transaction (parité Android
    /// `FavoriteDao.reorder`). Toujours scopé `playlistId` + `contentType` : une autre liste n'est
    /// jamais touchée. Les ids absents de `orderedItemIds` ne sont pas modifiés.
    func reorderFavorites(playlistId: String, contentType: ContentType, orderedItemIds: [String]) throws {
        try writer.write { db in
            for (index, itemId) in orderedItemIds.enumerated() {
                try db.execute(
                    sql: """
                        UPDATE favorites SET sortOrder = ?
                        WHERE playlistId = ? AND contentType = ? AND itemId = ?
                        """,
                    arguments: [index + 1, playlistId, contentType.rawValue, itemId])
            }
        }
    }

    func removeFavorite(playlistId: String, contentType: ContentType, itemId: String) throws {
        try writer.write { db in
            _ = try FavoriteRecord
                .filter(Column("playlistId") == playlistId)
                .filter(Column("contentType") == contentType.rawValue)
                .filter(Column("itemId") == itemId)
                .deleteAll(db)
        }
    }

    func isFavorite(playlistId: String, contentType: ContentType, itemId: String) throws -> Bool {
        try writer.read { db in
            try FavoriteRecord
                .filter(Column("playlistId") == playlistId)
                .filter(Column("contentType") == contentType.rawValue)
                .filter(Column("itemId") == itemId)
                .fetchCount(db) > 0
        }
    }

    func favorites(playlistId: String, contentType: ContentType) throws -> [FavoriteRecord] {
        try writer.read { db in
            try FavoriteRecord
                .filter(Column("playlistId") == playlistId)
                .filter(Column("contentType") == contentType.rawValue)
                .order(Column("sortOrder").asc, Column("addedAt").desc)
                .fetchAll(db)
        }
    }

    // MARK: - Chaînes masquées (scopées par `playlistId`)

    func hide(playlistId: String, streamId: String) throws {
        let record = HiddenChannelRecord(playlistId: playlistId, streamId: streamId)
        try writer.write { db in try record.insert(db, onConflict: .replace) }
    }

    func unhide(playlistId: String, streamId: String) throws {
        try writer.write { db in
            _ = try HiddenChannelRecord
                .filter(Column("playlistId") == playlistId)
                .filter(Column("streamId") == streamId)
                .deleteAll(db)
        }
    }

    func hiddenStreamIds(playlistId: String) throws -> Set<String> {
        try writer.read { db in
            let rows = try HiddenChannelRecord.filter(Column("playlistId") == playlistId).fetchAll(db)
            return Set(rows.map(\.streamId))
        }
    }

    func restoreAllHidden(playlistId: String) throws {
        try writer.write { db in
            _ = try HiddenChannelRecord.filter(Column("playlistId") == playlistId).deleteAll(db)
        }
    }

    // MARK: - Positions de lecture (reprise VOD)

    func savePosition(_ record: PlaybackPositionRecord) throws {
        try writer.write { db in try record.insert(db, onConflict: .replace) }
    }

    func position(contentKey: String) throws -> PlaybackPositionRecord? {
        try writer.read { db in try PlaybackPositionRecord.fetchOne(db, key: contentKey) }
    }

    func recentPositions(limit: Int = 20) throws -> [PlaybackPositionRecord] {
        try writer.read { db in
            try PlaybackPositionRecord.order(Column("updatedAt").desc).limit(limit).fetchAll(db)
        }
    }

    // MARK: - Suppression par liste / effacement total (loi 25)

    /// Retrait d'une liste : purge **ses** favoris et **ses** chaînes masquées.
    func purgePlaylist(_ playlistId: String) throws {
        try writer.write { db in
            _ = try FavoriteRecord.filter(Column("playlistId") == playlistId).deleteAll(db)
            _ = try HiddenChannelRecord.filter(Column("playlistId") == playlistId).deleteAll(db)
        }
    }

    /// Dernière liste retirée / déconnexion totale : efface **toute** la base (loi 25).
    func clearAll() throws {
        try writer.write { db in
            _ = try CategoryRecord.deleteAll(db)
            _ = try LiveChannelRecord.deleteAll(db)
            _ = try MovieRecord.deleteAll(db)
            _ = try SeriesRecord.deleteAll(db)
            _ = try PlaybackPositionRecord.deleteAll(db)
            _ = try CastIndexRecord.deleteAll(db)
            _ = try FavoriteRecord.deleteAll(db)
            _ = try HiddenChannelRecord.deleteAll(db)
        }
    }
}
