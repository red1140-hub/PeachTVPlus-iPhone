import Foundation

/// Persistance de l'état multi-listes. Le repository ne connaît que ce protocole.
/// Implémentation par défaut (M2) : `KeychainPlaylistStore` (chiffré). `InMemoryPlaylistStore`
/// reste utilisé par les tests.
protocol PlaylistStoring: AnyObject {
    func load() -> PlaylistState
    func save(_ state: PlaylistState)
    /// Efface **réellement** le store (déconnexion / dernière liste retirée, loi 25).
    func clear()
}

extension PlaylistStoring {
    /// Par défaut : écrire l'état vide. `KeychainPlaylistStore` retire réellement le blob.
    func clear() { save(.empty) }
}

final class InMemoryPlaylistStore: PlaylistStoring {
    private var state: PlaylistState
    init(_ state: PlaylistState = .empty) { self.state = state }
    func load() -> PlaylistState { state }
    func save(_ state: PlaylistState) { self.state = state }
}

/// Résultat de l'ajout d'une liste M3U (6 cas ; `LoginResult` Xtream n'a pas ces cas).
enum M3uAddResult: Equatable {
    case success
    case invalidLink
    case duplicate
    case emptyPlaylist
    case cleartextNotConsented
    case networkError
}

/// Point d'entrée data unique (login + catalogue + gestion des listes).
///
/// Réseau + mapping + **multi-listes** (store Keychain par défaut, `playlistEpoch`) + hooks
/// de **cache catalogue** (M2, GRDB) : `resetForSourceChange()` vide le cache en gardant
/// favoris/masquées (scopés `playlistId`) ; retirer une liste purge ses favoris/masquées ;
/// retirer la dernière efface tout (loi 25). `catalog` est optionnel pour que les tests
/// réseau/listes tournent sans base.
@MainActor
final class XtreamRepository {
    private let session: URLSession
    private let store: PlaylistStoring
    private let catalog: CatalogStore?
    private let m3uClient: M3uFetching?
    /// URLs de flux M3U (mémoire seule) ; vidée à chaque changement de source (`resetForSourceChange`).
    let m3uTable: M3uStreamTable
    private(set) var state: PlaylistState
    private(set) var playlistEpoch: Int = 0

    init(session: URLSession = .shared,
         store: PlaylistStoring = KeychainPlaylistStore(),
         catalog: CatalogStore? = nil,
         m3uClient: M3uFetching? = nil,
         m3uTable: M3uStreamTable = M3uStreamTable()) {
        self.session = session
        self.store = store
        self.catalog = catalog
        self.m3uClient = m3uClient
        self.m3uTable = m3uTable
        self.state = store.load()
    }

    // MARK: - Listes

    var playlists: [Playlist] { state.items }
    var activePlaylist: Playlist? { state.active }
    /// Identifiants Xtream de la liste active. **`nil` pour une liste M3U** : c'est LA garde qui
    /// empêche tout appel `player_api` (et toute fuite de l'origine M3U) vers un hôte M3U —
    /// `currentAPI()` et `AppContainer.activeFactory` en dépendent.
    var activeCredentials: XtreamCredentials? {
        guard let active = state.active, active.kind == .xtream else { return nil }
        return active.credentials
    }
    /// Lien M3U de la liste active (SECRET — réservé à `M3uSource`, jamais affiché ni journalisé).
    var activeM3uLink: String? {
        guard let active = state.active, active.kind == .m3u else { return nil }
        return active.m3uURL
    }
    var isM3uActive: Bool { state.active?.kind == .m3u }
    var isLoggedIn: Bool { state.active != nil }

    func addOrActivate(_ credentials: XtreamCredentials) {
        let playlist = Playlist(credentials: credentials)
        let previous = state.activeId
        if !state.items.contains(where: { $0.id == playlist.id }) {
            state.items.append(playlist)
        }
        state.activeId = playlist.id
        if previous != playlist.id { resetForSourceChange() }
        store.save(state)
    }

    /// Met à jour les identifiants d'une liste **existante, sans la recréer**.
    /// - Mot de passe seul (ou adresse normalisée identique) → l'`id` dérivé ne change pas :
    ///   favoris, chaînes masquées et cache catalogue **conservés**. Il suffit de resauvegarder
    ///   (l'appelant rafraîchit le coffre d'identifiants pour les prochaines URLs de flux).
    /// - Serveur ou utilisateur changé → l'`id` (dérivé de serveur+utilisateur) change : on
    ///   remplace l'entrée **en place** (même position), on purge les données scopées à l'ancien
    ///   id (devenues orphelines), et si la liste éditée était active on invalide le cache
    ///   catalogue (la source est réellement différente).
    func updatePlaylist(oldId: String, to credentials: XtreamCredentials) {
        // L'édition d'un lien M3U n'existe pas (garde dans le code, pas seulement dans l'UI).
        guard let index = state.items.firstIndex(where: { $0.id == oldId }),
              state.items[index].kind == .xtream else { return }
        let updated = Playlist(credentials: credentials)
        let wasActive = (state.activeId == oldId)

        state.items[index] = updated

        if updated.id != oldId {
            // Dédoublonnage par id (si l'édition fait coïncider la liste avec une autre déjà là).
            var seen = Set<String>()
            state.items = state.items.filter { seen.insert($0.id).inserted }
            if wasActive { state.activeId = updated.id }

            // Données scopées à l'ancien id → orphelines : on les purge.
            do { try catalog?.purgePlaylist(oldId) }
            catch { RedactingLogger.error("Purge liste (édition) échouée — \(error)") }

            if wasActive { resetForSourceChange() }   // source différente → cache invalide
        }
        store.save(state)
    }

    func setActivePlaylist(_ id: String) {
        guard state.activeId != id, state.items.contains(where: { $0.id == id }) else { return }
        state.activeId = id
        resetForSourceChange()
        store.save(state)
    }

    func removePlaylist(_ id: String) {
        let wasActive = (state.activeId == id)
        state.items.removeAll { $0.id == id }
        if wasActive {
            state.activeId = state.items.first?.id
            resetForSourceChange()
        }
        // Retrait d'une liste → purge SES favoris + chaînes masquées (scopés `playlistId`).
        do { try catalog?.purgePlaylist(id) }
        catch { RedactingLogger.error("Purge de la liste échouée — \(error)") }

        if state.items.isEmpty {
            // Dernière liste retirée = tout effacer (loi 25) : base + Keychain.
            do { try catalog?.clearAll() }
            catch { RedactingLogger.error("Effacement total du cache échoué — \(error)") }
            store.clear()
        } else {
            store.save(state)
        }
    }

    /// Changement de source active → le cache catalogue devient invalide. On incrémente
    /// l'epoch ; tout `refresh*` en vol capture l'epoch et **abandonne** son écriture si
    /// l'epoch a changé entre-temps (anti-données-fantômes). On **vide le cache catalogue**
    /// (categories/channels/movies/series/positions/cast) mais **conserve** favoris/masquées.
    func resetForSourceChange() {
        playlistEpoch += 1
        m3uTable.clear()        // URLs de flux M3U : mémoire seule, jamais gardées d'une source à l'autre
        do { try catalog?.clearCatalog() }
        catch { RedactingLogger.error("Vidage du cache catalogue échoué — \(error)") }
    }

    // MARK: - Ajout d'une liste M3U (lien)

    /// `true` si ce lien (déjà normalisé) est déjà dans les listes (comparaison insensible à la casse).
    func hasM3uLink(_ normalized: String) -> Bool {
        state.items.contains { $0.m3uURL?.caseInsensitiveCompare(normalized) == .orderedSame }
    }

    /// Valide le lien en **téléchargeant réellement** la playlist (0 chaîne ⇒ `emptyPlaylist`),
    /// puis l'ajoute (id aléatoire persisté), l'active et **pré-remplit** le Direct (cache GRDB +
    /// table d'URLs) avec ce même téléchargement — pas de second téléchargement au 1er affichage.
    /// `link` est (re)normalisé ici. Le consentement HTTP est contrôlé par le client.
    func addM3uPlaylist(link: String, activate: Bool = true) async -> M3uAddResult {
        guard let normalized = M3uLink.normalize(link),
              let playlist = Playlist(m3uLink: normalized) else { return .invalidLink }
        guard !hasM3uLink(normalized) else { return .duplicate }
        guard let m3uClient else { return .networkError }

        let entries: [M3uEntry]
        do {
            entries = try await m3uClient.fetch(link: normalized)
        } catch let error as M3uError {
            switch error {
            case .emptyPlaylist:                     return .emptyPlaylist
            case .invalidLink, .schemeNotAllowed:    return .invalidLink
            case .cleartextNotConsented:             return .cleartextNotConsented
            default:
                RedactingLogger.m3uError("M3U : ajout échoué (\(error))")   // cas énuméré, sans URL
                return .networkError
            }
        } catch {
            return .networkError                      // annulation ou inconnu : jamais loguer l'erreur brute
        }
        // Doublon apparu pendant le téléchargement (deux ajouts concurrents).
        guard !hasM3uLink(normalized) else { return .duplicate }

        let previous = state.activeId
        state.items.append(playlist)
        if activate {
            state.activeId = playlist.id
            if previous != playlist.id { resetForSourceChange() }
        } else if state.activeId == nil {
            state.activeId = playlist.id
            resetForSourceChange()
        }
        store.save(state)

        // Pré-remplissage du Direct (hors main pour le mappage ; refus si la source a rebasculé).
        if state.activeId == playlist.id {
            let epoch = playlistEpoch
            let tableEpoch = m3uTable.currentEpoch
            let mapped = await Task.detached(priority: .userInitiated) { M3uMapping.map(entries) }.value
            if epoch == playlistEpoch, m3uTable.replace(with: mapped.urls, ifEpoch: tableEpoch) {
                do { try catalog?.replaceLive(categories: mapped.categories, channels: mapped.channels) }
                catch { RedactingLogger.m3uError("M3U : écriture du cache Direct échouée") }
            }
        }
        return .success
    }

    // MARK: - Login

    func login(_ credentials: XtreamCredentials, activate: Bool = true) async -> LoginResult {
        let api = XtreamAPI(urlFactory: XtreamURLFactory(credentials: credentials), session: session)
        do {
            let auth = try await api.authenticate()
            guard let info = auth.userInfo else { return .invalidCredentials }
            if info.auth?.intValue == 0 { return .invalidCredentials }
            let status = (info.status ?? "").lowercased()
            if !status.isEmpty && status != "active" { return .expired }
            let account = XtreamMapping.accountInfo(from: info)
            if activate { addOrActivate(credentials) }
            return .success(account)
        } catch let apiError as APIError {
            switch apiError {
            case .decoding, .emptyResponse, .invalidResponse:
                return .invalidCredentials
            case .http(let code):
                return (code == 401 || code == 403) ? .invalidCredentials
                                                    : .networkError("Erreur serveur (\(code))")
            case .transport(let message):
                return .networkError(message)
            }
        } catch {
            return .networkError(error.localizedDescription)
        }
    }

    // MARK: - Catalogue (M1 : fetch direct, tolérant ; cache GRDB = M2)

    /// Client réseau de la liste Xtream active (`nil` si aucune / M3U). Interne : la synchro du
    /// catalogue le capture sur le main actor puis l'utilise **hors** du main actor (struct valeur).
    func currentAPI() -> XtreamAPI? {
        guard let credentials = activeCredentials else { return nil }
        return XtreamAPI(urlFactory: XtreamURLFactory(credentials: credentials), session: session)
    }

    // Ces 6 méthodes **propagent** désormais l'erreur (réseau/HTTP/décodage) au lieu de la
    // transformer en `[]`. C'est `CatalogSyncService` qui l'attrape et la remonte à l'UI.
    // Le décodage par élément (voir `XtreamAPI.getArray`) évite qu'un item fautif vide la liste.

    func liveCategories() async throws -> [Category] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.categories(from: try await api.liveCategories(), type: .live)
    }

    func liveChannels(categoryId: String?) async throws -> [LiveChannel] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.liveChannels(from: try await api.liveStreams(categoryId: categoryId))
    }

    func vodCategories() async throws -> [Category] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.categories(from: try await api.vodCategories(), type: .vod)
    }

    func movies(categoryId: String?) async throws -> [Movie] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.movies(from: try await api.movies(categoryId: categoryId))
    }

    func seriesCategories() async throws -> [Category] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.categories(from: try await api.seriesCategories(), type: .series)
    }

    func seriesList(categoryId: String?) async throws -> [Series] {
        guard let api = currentAPI() else { return [] }
        return XtreamMapping.seriesList(from: try await api.seriesList(categoryId: categoryId))
    }

    func movieDetail(for movie: Movie) async -> MovieDetail? {
        guard let api = currentAPI() else { return nil }
        guard let dto = try? await api.vodInfo(vodId: movie.id) else { return nil }
        return XtreamMapping.movieDetail(from: dto, base: movie)
    }

    func seriesDetail(for series: Series) async -> SeriesDetail? {
        guard let api = currentAPI() else { return nil }
        guard let dto = try? await api.seriesInfo(seriesId: series.id) else { return nil }
        return XtreamMapping.seriesDetail(from: dto, base: series)
    }

    func shortEpg(streamId: String, limit: Int = 4) async -> [EpgProgramme] {
        guard let api = currentAPI() else { return [] }
        guard let dto = try? await api.shortEpg(streamId: streamId, limit: limit) else { return [] }
        return XtreamMapping.epgProgrammes(from: dto)
    }

    /// EPG complet du jour d'une chaîne (guide horaire + rattrapage), à la demande.
    func fullEpg(streamId: String) async -> [EpgProgramme] {
        guard let api = currentAPI() else { return [] }
        guard let dto = try? await api.simpleDataTable(streamId: streamId) else { return [] }
        return XtreamMapping.epgProgrammes(from: dto)
    }
}
