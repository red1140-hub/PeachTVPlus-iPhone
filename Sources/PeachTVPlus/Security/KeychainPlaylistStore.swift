import Foundation

/// Représentation **persistée** du store multi-listes (sérialisée en un seul blob JSON,
/// chiffré au repos par le Keychain). Les modèles du domaine (`Playlist`, `XtreamCredentials`)
/// ne sont pas `Codable` à dessein (l'`id` est dérivé) : on persiste cette forme explicite.
private struct PersistedPlaylists: Codable, Equatable {
    var activeId: String?
    var items: [PersistedPlaylist]

    init(_ state: PlaylistState) {
        activeId = state.activeId
        items = state.items.map { playlist in
            switch playlist.kind {
            case .xtream:
                // Forme historique : aucune clé nouvelle écrite (blob identique à l'ancien).
                return PersistedPlaylist(serverUrl: playlist.credentials.serverUrl,
                                         username: playlist.credentials.username,
                                         password: playlist.credentials.password)
            case .m3u:
                // `serverUrl`/`username` = gabarit d'affichage (origine, hôte) ; le lien SECRET
                // n'existe que dans `m3uUrl` (même blob chiffré, aucun autre emplacement).
                return PersistedPlaylist(serverUrl: playlist.credentials.serverUrl,
                                         username: playlist.credentials.username,
                                         password: "",
                                         type: PlaylistKind.m3u.rawValue,
                                         m3uUrl: playlist.m3uURL,
                                         id: playlist.id)
            }
        }
    }

    func toState() -> PlaylistState {
        let playlists: [Playlist] = items.compactMap { item in
            // `type` absent (ancien blob) ⇒ Xtream.
            if item.type == PlaylistKind.m3u.rawValue {
                // M3U sans lien ou sans id ⇒ entrée IGNORÉE (jamais de crash ni d'effacement).
                guard let link = item.m3uUrl, !link.isEmpty,
                      let id = item.id, !id.isEmpty else { return nil }
                return Playlist(m3uLink: link, id: id)
            }
            return Playlist(credentials: XtreamCredentials(serverUrl: item.serverUrl,
                                                           username: item.username,
                                                           password: item.password))
        }
        // `activeId` ne reste valide que s'il désigne encore une liste présente.
        let active = playlists.contains { $0.id == activeId } ? activeId : playlists.first?.id
        return PlaylistState(activeId: active, items: playlists)
    }
}

/// Champs `type` / `m3uUrl` / `id` **optionnels** : un blob écrit avant la source M3U (sans ces
/// clés) se décode tel quel (synthèse `decodeIfPresent`) — sinon il serait vu « corrompu » et
/// **effacé** (perte de toutes les listes Xtream). Ne JAMAIS rendre ces champs obligatoires.
private struct PersistedPlaylist: Codable, Equatable {
    let serverUrl: String
    let username: String
    let password: String
    var type: String? = nil        // absent ⇒ "xtream"
    var m3uUrl: String? = nil      // SECRET (lien M3U)
    var id: String? = nil          // id aléatoire des listes M3U
}

/// Persistance **chiffrée** des listes (Keychain pur, option A de `docs/security.md §2.1`).
/// Remplace `InMemoryPlaylistStore` (M1) comme store par défaut du `XtreamRepository`.
/// Équivalent iOS du `SecureSessionStore` Tink v2 d'Android.
final class KeychainPlaylistStore: PlaylistStoring {
    private let keychain: KeychainStore
    private let account = "xtream_playlists_v2"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    func load() -> PlaylistState {
        // 1) Lecture brute. Un échec = transitoire (verrou…) → NE RIEN effacer, repartir vide.
        let data: Data?
        do {
            data = try keychain.get(account: account)
        } catch {
            RedactingLogger.error("Keychain: lecture listes échouée (transitoire) — \(error)")
            return .empty
        }
        guard let data else { return .empty }   // absence légitime (1er lancement)

        // 2) Décodage. Blob présent mais illisible = corruption PERMANENTE → effacer et repartir
        //    propre (sinon boucle d'échec au lancement). cf. §2.3.
        do {
            return try decoder.decode(PersistedPlaylists.self, from: data).toState()
        } catch {
            RedactingLogger.error("Keychain: blob listes corrompu — réinitialisation")
            try? keychain.remove(account: account)
            return .empty
        }
    }

    func save(_ state: PlaylistState) {
        do {
            let data = try encoder.encode(PersistedPlaylists(state))
            try keychain.set(data, account: account)
        } catch {
            RedactingLogger.error("Keychain: sauvegarde listes échouée — \(error)")
        }
    }

    func clear() {
        try? keychain.remove(account: account)
    }
}
