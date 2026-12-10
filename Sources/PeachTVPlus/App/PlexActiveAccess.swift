import Foundation
import Combine

/// Accès Plex **réel** au serveur actif (Task 16). Regroupe le `PlexProvider` (qui satisfait toutes les
/// sources : accueil, bibliothèque, fiches film/série, recherche), le serveur actif et le coffre de
/// jetons (pour « Reconnecter »). Le jeton est lu au Keychain à la construction et n'est jamais exposé
/// ici ni journalisé.
struct PlexActiveAccess {
    let server: PlexServer
    let store: PlexCredentialStore
    let provider: PlexProvider

    var home: PlexHomeSource { provider }
    var library: PlexLibrarySource { provider }
    var series: PlexSeriesSource { provider }

    /// Ce que `SearchView` reçoit quand un serveur Plex est actif.
    var searchAccess: PlexSearchAccess {
        PlexSearchAccess(provider: provider, store: store, server: server)
    }
}

/// Fabrique pure (sans I/O réseau) : lit le serveur actif et son jeton dans le coffre.
enum PlexActiveAccessFactory {
    /// Construit le provider d'un serveur donné. Point unique de construction (réutilisé par
    /// `PlexLibrarySourceFactory`). `consent` = consentement HTTP par hôte de l'app.
    static func makeProvider(server: PlexServer, token: String,
                             consent: CleartextConsent = CleartextConsent()) -> PlexProvider {
        let builder = PlexURLBuilder(server: server, token: token)
        let api = PlexAPI(builder: builder, token: token, clientId: PlexClientIdentifier.current,
                          consent: consent)
        return PlexProvider(api: api, builder: builder, token: token)
    }

    /// `nil` si aucun serveur actif, ou si son jeton est absent/vide (les écrans montrent alors
    /// `.noServer`). Jamais de jeton en clair hors Keychain.
    static func make(store: PlexCredentialStore,
                     consent: CleartextConsent = CleartextConsent()) -> PlexActiveAccess? {
        guard let id = store.activeServerId,
              let server = store.servers().first(where: { $0.id == id }),
              let token = store.token(for: id), !token.isEmpty else { return nil }
        return PlexActiveAccess(server: server, store: store,
                                provider: makeProvider(server: server, token: token, consent: consent))
    }
}

/// Modèle observable du Plex actif : recalcule l'accès quand `plexActiveServerDidChange` est posté
/// (bascule, retrait, ajout/reconnexion du serveur actif). `epoch` s'incrémente à chaque recalcul pour
/// que les vues rechargent (y compris quand seul le jeton change, l'id restant identique).
@MainActor
final class PlexActiveAccessModel: ObservableObject {
    @Published private(set) var access: PlexActiveAccess?
    @Published private(set) var epoch = 0

    private let resolve: () -> PlexActiveAccess?
    private var cancellable: AnyCancellable?
    /// Appelé à CHAQUE changement d'identité Plex (bascule, retrait, reconnexion, purge) : sert à vider les
    /// caches mémoire dépendants du compte (ex. biographies d'acteurs), pour éviter toute fuite inter-compte.
    var onIdentityChange: (() -> Void)?

    init(center: NotificationCenter = .default, resolve: @escaping () -> PlexActiveAccess?) {
        self.resolve = resolve
        self.access = resolve()
        cancellable = center.publisher(for: .plexActiveServerDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
    }

    /// Relit le serveur actif / son jeton (aussi appelé après la purge loi 25).
    func refresh() {
        PlexImageMemoryCache.shared.removeAll()     // images d'un autre serveur / session : jamais conservées
        onIdentityChange?()
        access = resolve()
        epoch += 1
    }
}

/// Purge Plex (loi 25) : unités pures, testables sans réseau. L'appelant (`AppContainer`) les accroche
/// au chemin « dernière liste retirée ».
enum PlexDataPurge {
    /// Clés des téléchargements Plex (`playlistId` préfixé `plex:`) à supprimer (fichiers compris, via
    /// `DownloadManager.remove`).
    static func plexDownloadKeys(in records: [DownloadRecord]) -> [String] {
        records.filter { PlexDownloadSource.isPlex(playlistId: $0.playlistId) }.map(\.contentKey)
    }

    /// Hôtes des serveurs Plex (clés des consentements HTTP à révoquer).
    static func consentHosts(for servers: [PlexServer]) -> [String] {
        servers.compactMap { $0.address.host }
    }

    /// Révoque les consentements HTTP des hôtes Plex **avant** d'effacer le coffre (les serveurs y sont
    /// lus), puis efface serveurs + jetons + jeton de compte.
    static func wipe(store: PlexCredentialStore, consent: CleartextConsent,
                     defaults: UserDefaults = .standard) {
        for host in consentHosts(for: store.servers()) { consent.revoke(host: host) }
        store.wipeAll()
        // UUID d'appareil Plex (le `static let cached` ne se réinitialise qu'au prochain lancement).
        defaults.removeObject(forKey: PlexClientIdentifier.storageKey)
    }

    /// Un autre serveur listé partage-t-il cet hôte ? (pour ne pas révoquer un consentement encore utile).
    static func hostIsShared(_ host: String?, amongRemaining servers: [PlexServer]) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return servers.contains { $0.address.host?.lowercased() == host }
    }
}
