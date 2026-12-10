import Foundation

/// Coffre d'identifiants **thread-safe** : le délégué `URLSession` background du
/// `DownloadManager` tourne hors du main actor et a besoin des identifiants pour réinjecter
/// `__cred__`. On ne peut donc pas lui faire lire `XtreamRepository` (@MainActor) directement.
/// `AppContainer` tient ce coffre à jour à chaque changement de listes.
final class CredentialsVault: @unchecked Sendable {
    private var map: [String: XtreamCredentials] = [:]
    private let lock = NSLock()

    func set(_ playlists: [Playlist]) {
        lock.lock(); defer { lock.unlock() }
        // Les listes M3U sont EXCLUES : leur `credentials` n'est qu'un gabarit d'affichage et le
        // téléchargement n'a rien à réinjecter pour elles (Direct non téléchargeable).
        map = Dictionary(playlists.filter { $0.kind == .xtream }.map { ($0.id, $0.credentials) },
                         uniquingKeysWith: { a, _ in a })
    }

    func credentials(for playlistId: String) -> XtreamCredentials? {
        lock.lock(); defer { lock.unlock() }
        return map[playlistId]
    }
}

/// Racine d'injection de dépendances (M5). Construit **un seul** writer GRDB partagé par le
/// catalogue et les téléchargements, le repository (câblé au cache), le gestionnaire de
/// téléchargements (avec le coffre d'identifiants), le consentement HTTP et le service de
/// synchronisation du catalogue. Centralise aussi le **retrait d'une liste** (purge ses
/// téléchargements + délègue au repository pour catalogue/Keychain). Voir `docs/PORT-SPEC.md §8`.
@MainActor
final class AppContainer: ObservableObject {

    /// Référence accessible à l'`AppDelegate` pour `handleEventsForBackgroundURLSession`.
    static private(set) var shared: AppContainer?

    let catalogStore: CatalogStore
    let downloadStore: DownloadStore
    let repository: XtreamRepository
    let consent: CleartextConsent
    let downloadManager: DownloadManager
    let catalogSync: CatalogSyncService
    /// Source M3U (lien) : téléchargement + table d'URLs de flux en mémoire.
    let m3u: M3uSource

    /// Source de contenu **locale** (onglet « Appareil ») : signets des fichiers/dossiers
    /// choisis par l'utilisateur. Légère, sans base ni réseau.
    let localMediaStore = LocalMediaStore()

    /// Coffre Keychain des serveurs/jetons Plex (thread-safe : lu par le délégué de téléchargement).
    let plexStore: PlexCredentialStore
    /// Plex **actif** (serveur + provider réel) ; `access == nil` ⇒ aucun serveur actif (écrans `.noServer`).
    let plexAccess: PlexActiveAccessModel
    /// Fiches acteur enrichies (bio/dates via `discover.provider.plex.tv`). **Opt-in** (Réglages, désactivé
    /// par défaut) + jeton de COMPTE mémorisé ; sinon AUCUN appel externe. Cache mémoire vidé à la purge.
    let plexPeople: PlexPersonProfileService

    private let vault = CredentialsVault()

    init(catalog: CatalogStore, downloads: DownloadStore, consent: CleartextConsent = CleartextConsent(),
         plexStore: PlexCredentialStore = PlexCredentialStore()) {
        self.catalogStore = catalog
        self.downloadStore = downloads
        self.consent = consent
        self.plexStore = plexStore
        let m3uTable = M3uStreamTable()
        let repo = XtreamRepository(catalog: catalog,
                                    m3uClient: M3uClient(consent: consent),
                                    m3uTable: m3uTable)
        let m3uSource = M3uSource(client: M3uClient(consent: consent), table: m3uTable,
                                  activeLink: { [weak repo] in repo?.activeM3uLink })
        self.repository = repo
        self.m3u = m3uSource
        self.catalogSync = CatalogSyncService(repository: repo, catalog: catalog, m3u: m3uSource)
        let accessModel = PlexActiveAccessModel(settler: .live(store: plexStore, consent: consent), resolve: {
            PlexActiveAccessFactory.make(store: plexStore, consent: consent)
        })
        self.plexAccess = accessModel
        // Seul le jeton de COMPTE (Keychain, lu à la demande) peut partir vers le service de métadonnées ;
        // jamais le jeton d'accès d'un serveur.
        let people = PlexPersonProfileService(
            api: PlexPeopleAPI(clientId: PlexClientIdentifier.current),
            accountToken: { plexStore.plexAccountToken })
        self.plexPeople = people
        // Tout changement d'identité Plex (bascule/retrait/reconnexion/purge) vide les biographies en mémoire.
        accessModel.onIdentityChange = { [weak people] in people?.clearCache() }

        let vault = self.vault
        // Résolution source-neutre : Xtream (`__cred__`) et Plex (`plex:<serverId>`, jeton relu au
        // Keychain à la volée + garde-fou d'hôte dans `PlexDownloadSource.resolve`).
        let plexResolver = PlexDownloadResolver(
            serverLookup: { serverId in plexStore.servers().first { $0.id == serverId } },
            tokenLookup: { serverId in plexStore.token(for: serverId) },
            consent: consent)
        self.downloadManager = DownloadManager(
            store: downloads,
            resolver: DownloadSourceRouter(
                xtream: XtreamDownloadSource { playlistId in vault.credentials(for: playlistId) },
                plex: plexResolver))

        refreshVault()
        AppContainer.shared = self
    }

    /// Accès Plex du serveur actif, recalculé à la demande (`nil` si aucun serveur / jeton).
    func plexActiveAccess() -> PlexActiveAccess? {
        PlexActiveAccessFactory.make(store: plexStore, consent: consent)
    }

    /// Accès pour `SearchView(plex:)` : un provider par serveur enregistré AVEC jeton (D3), construit par le
    /// point unique `PlexActiveAccessFactory.makeProvider` (le jeton de chaque serveur ne part que vers ce
    /// serveur). `nil` (aucun serveur avec jeton) ⇒ la recherche Plex reste inerte. Un seul serveur ⇒
    /// écran identique à l'ancien comportement.
    func plexSearchAccess() -> PlexSearchAccess? {
        let servers: [PlexServerSearchAccess] = plexStore.servers().compactMap { server in
            guard let token = plexStore.token(for: server.id), !token.isEmpty else { return nil }
            let provider = PlexActiveAccessFactory.makeProvider(server: server, token: token, consent: consent)
            return PlexServerSearchAccess(server: server, search: provider, detail: provider)
        }
        guard !servers.isEmpty else { return nil }
        return PlexSearchAccess(servers: servers, store: plexStore)
    }

    /// Conteneur de production (base sur disque ; repli mémoire si la base est indisponible).
    static func live() -> AppContainer {
        if let stores = try? AppDatabase.sharedOnDisk() {
            return AppContainer(catalog: stores.catalog, downloads: stores.downloads)
        }
        RedactingLogger.error("Base de cache indisponible — repli en mémoire")
        let stores = try! AppDatabase.sharedInMemory()
        return AppContainer(catalog: stores.catalog, downloads: stores.downloads)
    }

    /// Fabrique d'URLs de flux pour la liste active (identifiants réels). **`nil` si la liste
    /// active est M3U** (pas d'identifiants Xtream) : les sites Xtream-seulement (films, séries,
    /// rattrapage, EPG) deviennent des no-op au lieu d'appeler un hôte M3U.
    var activeFactory: XtreamURLFactory? {
        repository.activeCredentials.map(XtreamURLFactory.init)
    }

    /// `true` si la liste active est un lien M3U (Direct seulement).
    var isM3uActive: Bool { repository.isM3uActive }

    /// **Point d'entrée unique** de résolution d'une chaîne Direct en requête de lecture :
    /// Xtream → `PlaybackURLBuilder` (comportement historique) ; M3U → table d'URLs en mémoire
    /// (rechargée paresseusement après un relancement). `nil` ⇒ chaîne introuvable / playlist
    /// injoignable (l'UI affiche un message FR).
    func liveRequest(id: String, name: String) async -> PlaybackRequest? {
        if isM3uActive {
            do {
                let url = try await m3u.streamURL(for: id)
                return PlaybackRequest(url: url, title: name, isLive: true)
            } catch {
                // `error` = M3uError (cas énuméré, sans URL) ou annulation : jamais d'URL ici.
                RedactingLogger.m3uError("M3U : résolution du flux échouée (\(error))")
                return nil
            }
        }
        return activeFactory.map {
            PlaybackRequest(url: $0.liveStreamURL(id: id), title: name, isLive: true)
        }
    }

    func liveRequest(for channel: LiveChannel) async -> PlaybackRequest? {
        await liveRequest(id: channel.id, name: channel.name)
    }

    /// Au lancement : se rattacher aux téléchargements background survivants.
    func start() { downloadManager.restore() }

    /// Doit être appelé après toute mutation des listes (login, bascule, retrait).
    func refreshVault() { vault.set(repository.playlists) }

    /// Supprime des téléchargements : met `manager.remove` en file ET supprime tout de suite (synchrone,
    /// chemins capturés AVANT) les fichiers locaux — idempotent avec `manager.remove`.
    private func removeDownloads(keys: [String], records: [DownloadRecord]) {
        let wanted = Set(keys)
        let paths = records.filter { wanted.contains($0.contentKey) }.compactMap(\.localPath)
        for key in keys { downloadManager.remove(key) }
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
    }

    /// Retrait d'un serveur Plex : purge ses téléchargements (`plex:<serverId>`), fichiers compris.
    func removePlexDownloads(serverId: String) {
        let records = (try? downloadStore.all()) ?? []
        let playlistId = PlexDownloadSource.playlistId(serverId: serverId)
        removeDownloads(keys: records.filter { $0.playlistId == playlistId }.map(\.contentKey),
                        records: records)
    }

    /// Retrait d'une liste : annule + supprime ses téléchargements (fichiers compris), puis
    /// délègue au repository (qui purge le cache catalogue + le Keychain ; dernière liste →
    /// tout effacé, loi 25).
    func removePlaylist(_ id: String) {
        // `manager.remove` fait annulation + suppression du FICHIER + suppression de la ligne,
        // le tout sur sa file. On NE purge PAS la table en parallèle ici : cela supprimerait la
        // ligne avant que l'op asynchrone n'ait lu le chemin local → fichier orphelin sur disque.
        let records = (try? downloadStore.all()) ?? []
        // Dernière liste ⇒ tout effacer (loi 25) : on retire aussi les téléchargements Plex (fichiers
        // compris) par le même chemin `manager.remove`.
        let isLastPlaylist = repository.playlists.allSatisfy { $0.id == id }
        // Liste M3U en http:// : on retient son hôte pour révoquer le consentement s'il devient orphelin.
        let removedM3u = repository.playlists.first { $0.id == id && $0.kind == .m3u && !$0.credentials.isSecure }
        var keys = records.filter { $0.playlistId == id }.map(\.contentKey)
        if isLastPlaylist { keys += PlexDataPurge.plexDownloadKeys(in: records) }
        removeDownloads(keys: keys, records: records)

        repository.removePlaylist(id)
        if let host = removedM3u?.credentials.host,
           !repository.playlists.contains(where: { $0.credentials.host?.lowercased() == host.lowercased() }) {
            consent.revoke(host: host)      // l'hôte n'est plus utilisé par aucune liste
        }
        // Dernière liste retirée : filet de sécurité (loi 25) si des lignes subsistaient.
        if repository.playlists.isEmpty {
            try? downloadStore.clearAll()
            // Balayage FIFO APRÈS les `remove` en file : aucun fichier orphelin même si `clearAll`
            // a effacé les lignes avant qu'un `remove` n'ait relu son chemin.
            downloadManager.purgeAllFiles()
            SearchViewModel.wipeRecents()   // efface l'historique de recherche local (loi 25)
            localMediaStore.clearAll()      // signets « Appareil » (non scopés par liste → dernière liste seulement)
            // Plex : serveurs + jetons (Keychain) + consentements HTTP par hôte + caches.
            wipePlexIdentityAndCaches()
            consent.revokeAll()             // « tout effacer » : consentements Xtream aussi
        }
        refreshVault()
    }

    /// Partie Plex de « tout effacer » : serveurs + jetons + UUID d'appareil (`PlexDataPurge.wipe`),
    /// consentements HTTP des hôtes Plex, cache image mémoire, puis recalcul de l'accès actif.
    private func wipePlexIdentityAndCaches() {
        PlexDataPurge.wipe(store: plexStore, consent: consent)
        PlexImageMemoryCache.shared.removeAll()
        plexPeople.clearCache()                     // biographies en mémoire (loi 25)
        PlexActorMetadataOptIn.reset()              // l'option redevient « désactivée »
        plexAccess.refresh()
    }

    /// « Effacer les données Plex » (Réglages) : retire les téléchargements `plex:` (fichiers compris)
    /// puis serveurs, jetons, UUID d'appareil et consentements HTTP Plex. **Ne touche pas** aux données
    /// Xtream (listes, catalogue, favoris, téléchargements Xtream, consentements d'hôtes non-Plex).
    /// Réutilise les mêmes helpers que la purge « dernière liste » de `removePlaylist` (loi 25).
    func purgeAllPlexData() {
        let records = (try? downloadStore.all()) ?? []
        removeDownloads(keys: PlexDataPurge.plexDownloadKeys(in: records), records: records)
        wipePlexIdentityAndCaches()
    }
}
