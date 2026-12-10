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

// MARK: - Résolution de connexion (D4b)

/// Fonction de résolution injectable (tests : faux résolveur sans réseau).
typealias PlexResolveFunction = @Sendable (PlexServer, String) async -> PlexConnectionResolution

/// Échec de connexion présentable à l'utilisateur (un cas par issue non « résolue » de
/// `PlexConnectionResolution`). Aucun message ne contient d'URL, de nom de serveur ni de jeton.
enum PlexConnectionIssue: Equatable, Sendable {
    case tokenInvalid               // 401 : action « Corriger »
    case accessDenied(Int)          // 402/403/451 : « Réessayer », PAS de « Corriger »
    case localOnly
    case consentMissing
    case identityMismatch
    case unreachable

    /// `nil` pour `.resolved`. Switch exhaustif : un nouveau cas du résolveur casse la compilation ici.
    init?(_ resolution: PlexConnectionResolution) {
        switch resolution {
        case .resolved:               return nil
        case .unauthorized:           self = .tokenInvalid
        case .accessDenied(let code): self = .accessDenied(code)
        case .localOnly:              self = .localOnly
        case .consentMissing:         self = .consentMissing
        case .identityMismatch:       self = .identityMismatch
        case .unreachable:            self = .unreachable
        }
    }

    var message: String {
        switch self {
        case .tokenInvalid:
            return String(localized: "Le jeton Plex est expiré ou invalide. Corrige-le dans les serveurs.")
        case .accessDenied(let code):
            return PlexError.accessDenied(code).frenchMessage
        case .localOnly:
            return String(localized: "Serveur Plex trouvé, mais il n'est accessible que sur son réseau local (accès à distance non activé). Connecte-toi au même réseau ou active l'accès à distance sur le serveur.")
        case .consentMissing:
            return String(localized: "Ce serveur n'est joignable qu'en HTTP non chiffré. Autorise la connexion non chiffrée en reconnectant le serveur.")
        case .identityMismatch:
            return String(localized: "Ce n'est pas le bon serveur à cette adresse. Reconnecte le serveur ou relance la recherche de tes serveurs.")
        case .unreachable:
            return String(localized: "Serveur injoignable. Vérifie ta connexion au réseau.")
        }
    }

    /// Action « Corriger » (jeton) : uniquement pour un jeton invalide.
    var offersTokenFix: Bool { self == .tokenInvalid }
    /// Action « Reconnecter ou redécouvrir ».
    var offersReconnect: Bool { self == .identityMismatch || self == .consentMissing }
    /// Action « Réessayer ».
    var offersRetry: Bool {
        switch self {
        case .accessDenied, .localOnly, .unreachable: return true
        case .tokenInvalid, .consentMissing, .identityMismatch: return false
        }
    }
}

/// État de la liaison au serveur actif (affiché par l'UI).
enum PlexLinkState: Equatable, Sendable {
    case unknown
    case checking
    case direct
    case relay
    case issue(PlexConnectionIssue)
}

enum PlexSettleResult: Equatable, Sendable {
    /// `addressChanged` : l'adresse persistée vient de changer (les providers doivent être reconstruits).
    case resolved(PlexConnection, addressChanged: Bool)
    case issue(PlexConnectionIssue)
}

/// Résout puis PERSISTE la meilleure connexion d'un serveur (`updateAddress`). I/O hors main actor (struct
/// `Sendable`, méthode `async` non isolée) ; ne mute aucun état observé : l'appelant (MainActor) le fait.
struct PlexConnectionSettler: Sendable {
    let store: PlexCredentialStore
    let resolve: PlexResolveFunction

    /// Production : résolveur réel (sonde `GET /identity` puis `/library/sections`, consentement HTTP).
    static func live(store: PlexCredentialStore, consent: CleartextConsent = CleartextConsent()) -> PlexConnectionSettler {
        let resolver = PlexConnectionResolver(consent: consent)
        return PlexConnectionSettler(store: store, resolve: liveResolve(consent: consent, resolver: resolver))
    }

    /// Fonction de résolution réelle seule (écran de connexion, qui n'a pas encore enregistré le serveur).
    static func liveResolve(consent: CleartextConsent = CleartextConsent(),
                            resolver: PlexConnectionResolver? = nil) -> PlexResolveFunction {
        let resolver = resolver ?? PlexConnectionResolver(consent: consent)
        return { server, token in await resolver.resolve(server: server, token: token) }
    }

    /// `nil` = annulé, ou serveur retiré entre-temps : rien à appliquer.
    func settle(server: PlexServer, token: String) async -> PlexSettleResult? {
        let resolution = await resolve(server, token)
        if Task.isCancelled { return nil }      // un appel annulé renvoie un résultat sans valeur
        switch resolution {
        case .resolved(let connection):
            guard store.updateAddress(serverId: server.id, to: connection.url) else { return nil }
            let changed = PlexConnection.endpointKey(connection.url) != PlexConnection.endpointKey(server.address)
            return .resolved(connection, addressChanged: changed)
        case .unauthorized, .accessDenied, .localOnly, .consentMissing, .identityMismatch, .unreachable:
            guard let issue = PlexConnectionIssue(resolution) else { return nil }
            return .issue(issue)
        }
    }
}

/// Modèle observable du Plex actif : recalcule l'accès quand `plexActiveServerDidChange` est posté
/// (bascule, retrait, ajout/reconnexion du serveur actif). `epoch` s'incrémente à chaque recalcul pour
/// que les vues rechargent (y compris quand seul le jeton change, l'id restant identique).
///
/// Résolution de connexion (D4b) : étape **asynchrone séparée** (`resolveActive`), jamais dans `make`.
/// Déclencheurs : activation (`refresh`), ouverture de l'onglet Plex (`PlexHomeView`), reprise après échec
/// transport (`resolveAfterTransportFailure`, un seul repli par fenêtre de 30 s). Seul un serveur DÉCOUVERT
/// (`connections` non vide) est sondé ; un serveur manuel garde son comportement (aucune sonde).
@MainActor
final class PlexActiveAccessModel: ObservableObject {
    @Published private(set) var access: PlexActiveAccess?
    @Published private(set) var epoch = 0
    @Published private(set) var link: PlexLinkState = .unknown

    /// Durée pendant laquelle une résolution réussie reste valable (réouvertures d'onglet rapprochées).
    static let freshness: TimeInterval = 60
    /// Délai minimal entre deux replis sur échec transport (jamais de boucle).
    static let fallbackCooldown: TimeInterval = 30

    private let resolve: () -> PlexActiveAccess?
    private let settler: PlexConnectionSettler?
    private let now: () -> Date
    private var cancellable: AnyCancellable?
    private var resolutionTask: Task<Void, Never>?
    private var resolutionGeneration = 0
    private var inFlightServerId: String?
    private var lastSettled: (id: String, at: Date)?
    private var lastFallback: Date?
    /// Appelé à CHAQUE changement d'identité Plex (bascule, retrait, reconnexion, purge) : sert à vider les
    /// caches mémoire dépendants du compte (ex. biographies d'acteurs), pour éviter toute fuite inter-compte.
    var onIdentityChange: (() -> Void)?

    init(center: NotificationCenter = .default,
         settler: PlexConnectionSettler? = nil,
         now: @escaping () -> Date = { Date() },
         resolve: @escaping () -> PlexActiveAccess?) {
        self.resolve = resolve
        self.settler = settler
        self.now = now
        self.access = resolve()
        cancellable = center.publisher(for: .plexActiveServerDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
    }

    /// Relit le serveur actif / son jeton (aussi appelé après la purge loi 25). Lance ensuite la résolution
    /// de connexion (asynchrone) du serveur actif, s'il en a plusieurs candidates.
    func refresh() {
        PlexImageMemoryCache.shared.removeAll()     // images d'un autre serveur / session : jamais conservées
        onIdentityChange?()
        access = resolve()
        epoch += 1
        link = .unknown
        lastSettled = nil
        lastFallback = nil
        resolutionTask?.cancel()
        resolutionTask = nil
        guard settler != nil, access?.server.connections.isEmpty == false else { return }
        resolutionTask = Task { [weak self] in await self?.resolveActive(force: true) }
    }

    /// Résout la meilleure connexion du serveur actif. Sans effet si pas de résolveur, pas de serveur, serveur
    /// manuel (1 adresse) ou résolution récente/en cours (sauf `force`). Si l'adresse gagnante diffère :
    /// `updateAddress` (dans le settler), accès reconstruit et **`epoch++`** (les vues rechargent).
    func resolveActive(force: Bool = false) async {
        guard let settler, let access, !access.server.connections.isEmpty,
              let token = access.store.token(for: access.server.id), !token.isEmpty else { return }
        let server = access.server
        if !force {
            if inFlightServerId == server.id { return }
            if let last = lastSettled, last.id == server.id,
               now().timeIntervalSince(last.at) < Self.freshness { return }
        }
        resolutionGeneration += 1
        let generation = resolutionGeneration
        inFlightServerId = server.id
        if link == .unknown { link = .checking }

        let result = await settler.settle(server: server, token: token)   // I/O hors main actor

        if generation == resolutionGeneration { inFlightServerId = nil }
        // Annulé, remplacé par une résolution plus récente, ou serveur actif changé : résultat périmé.
        guard !Task.isCancelled, generation == resolutionGeneration,
              self.access?.server.id == server.id, let result else { return }
        switch result {
        case .resolved(let connection, let changed):
            link = connection.isRelay ? .relay : .direct
            lastSettled = (server.id, now())
            if changed {
                self.access = resolve()
                epoch += 1
            }
        case .issue(let issue):
            link = .issue(issue)    // pas de `lastSettled` : la prochaine ouverture d'onglet réessaie
        }
    }

    /// Repli sur échec transport (serveur actif devenu injoignable) : UNE résolution forcée, puis plus rien
    /// pendant `fallbackCooldown` (pas de boucle si la résolution ne change rien).
    func resolveAfterTransportFailure() async {
        let current = now()
        if let last = lastFallback, current.timeIntervalSince(last) < Self.fallbackCooldown { return }
        lastFallback = current
        await resolveActive(force: true)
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

    /// Hôtes d'UN serveur : adresse courante + hôtes de TOUTES ses `connections` (des connexions http sont
    /// persistées et peuvent porter un consentement). Sans doublon (insensible à la casse), ordre conservé.
    static func hosts(of server: PlexServer) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        let urls = [server.address] + server.connections.map(\.url)
        for host in urls.compactMap(\.host) where seen.insert(host.lowercased()).inserted {
            out.append(host)
        }
        return out
    }

    /// Hôtes des serveurs Plex (clés des consentements HTTP à révoquer) : adresses ET connexions.
    static func consentHosts(for servers: [PlexServer]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for host in servers.flatMap(hosts(of:)) where seen.insert(host.lowercased()).inserted {
            out.append(host)
        }
        return out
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
        return servers.contains { server in
            hosts(of: server).contains { $0.lowercased() == host }
        }
    }
}
