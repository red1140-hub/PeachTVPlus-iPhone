import Foundation

/// Table `channelId → URL de flux` **EN MÉMOIRE seulement** (équivalent de la map `m3uUrls`
/// Android). Les URLs de flux M3U sont des secrets potentiels : **jamais** écrites en GRDB, en
/// fichier, en `UserDefaults`, en cache d'état ni dans `FavoriteRecord`. Vidée à la bascule de
/// liste, au retrait de la liste et à « tout effacer ». Thread-safe (verrou).
///
/// `epoch` : incrémenté à chaque `clear()` ; un téléchargement qui a démarré avant un `clear()`
/// ne peut donc plus écrire sa table (anti-données-fantômes, comme `playlistEpoch`).
final class M3uStreamTable: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String: String] = [:]
    private var loadedAt: Date?
    private var epoch = 0

    var currentEpoch: Int { lock.lock(); defer { lock.unlock() }; return epoch }
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return urls.isEmpty }
    var lastLoadedAt: Date? { lock.lock(); defer { lock.unlock() }; return loadedAt }

    func url(for channelId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return urls[channelId]
    }

    /// Remplace la table si l'epoch n'a pas bougé. `false` ⇒ écriture abandonnée.
    @discardableResult
    func replace(with newURLs: [String: String], ifEpoch expected: Int, at date: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard epoch == expected else { return false }
        urls = newURLs
        loadedAt = date
        return true
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        urls = [:]
        loadedAt = nil
        epoch += 1
    }
}

/// Orchestre le téléchargement de la playlist M3U **active** : un seul téléchargement concurrent,
/// délai minimum 30 s entre deux téléchargements (sauf `force` ou table vide), résolution
/// paresseuse des URLs de flux (relance de l'app : cache GRDB présent, table vide).
@MainActor
final class M3uSource {
    static let minInterval: TimeInterval = 30      // M3U_MIN_INTERVAL Android

    private let client: M3uFetching
    private let table: M3uStreamTable
    private let activeLink: @MainActor () -> String?
    private let now: () -> Date
    private var inflight: Task<M3uCatalog, Error>?

    init(client: M3uFetching, table: M3uStreamTable,
         activeLink: @escaping @MainActor () -> String?,
         now: @escaping () -> Date = { Date() }) {
        self.client = client
        self.table = table
        self.activeLink = activeLink
        self.now = now
    }

    var isTableEmpty: Bool { table.isEmpty }

    /// Télécharge + parse + remplit la table. `nil` ⇒ pas de liste M3U active, ou téléchargement
    /// ignoré (anti-martèlement). Le **catalogue** retourné est à écrire par l'appelant (GRDB).
    func refresh(force: Bool) async throws -> M3uCatalog? {
        if let inflight { return try await inflight.value }
        guard let link = activeLink() else { return nil }
        if !force, !table.isEmpty, let last = table.lastLoadedAt,
           now().timeIntervalSince(last) < Self.minInterval { return nil }

        let epoch = table.currentEpoch
        let tableRef = self.table
        let clientRef = self.client
        let startedAt = now()
        let task = Task<M3uCatalog, Error> {
            let entries = try await clientRef.fetch(link: link)
            let catalog = await Task.detached(priority: .userInitiated) { M3uMapping.map(entries) }.value
            // La liste active a changé pendant le téléchargement → on jette (pas d'écriture).
            guard tableRef.replace(with: catalog.urls, ifEpoch: epoch, at: startedAt) else { throw CancellationError() }
            return catalog
        }
        inflight = task
        defer { inflight = nil }
        return try await task.value
    }

    /// URL de flux d'une chaîne M3U. Id absent (relance, table vide) ⇒ recharge la playlist
    /// (`force` si la table est vide) puis relit ; toujours introuvable ⇒ `channelNotFound`.
    func streamURL(for channelId: String) async throws -> URL {
        if table.url(for: channelId) == nil {
            _ = try await refresh(force: table.isEmpty)
        }
        guard let raw = table.url(for: channelId),
              let url = URL(string: raw), URLGuard.isPlayable(url) else {
            throw M3uError.channelNotFound
        }
        return url
    }
}
