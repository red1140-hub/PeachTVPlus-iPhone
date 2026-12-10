import Foundation

/// Accès « profil enrichi d'une personne » pour l'UI. Injectable (tests : doublure).
protocol PlexPersonProfiling: Sendable {
    /// `true` seulement si l'utilisateur a activé l'option ET mémorisé un jeton de compte.
    var isEnabled: Bool { get }
    func profile(tagKey: String) async -> PlexPersonProfile?
}

/// Case d'opt-in des Réglages (**désactivée par défaut**). Simple booléen : ce n'est pas un secret.
enum PlexActorMetadataOptIn {
    static let key = "plex.actorMetadata.optIn"
    static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: key) }
    static func reset(_ defaults: UserDefaults = .standard) { defaults.removeObject(forKey: key) }
}

/// Politique de jeton (décision utilisateur, non négociable) : **aucun appel** à `discover.provider.plex.tv`
/// sans (1) case d'opt-in activée ET (2) jeton de COMPTE mémorisé. Le jeton d'accès d'un serveur n'est jamais
/// lu ici. Cache **mémoire seulement** (borné), vidé par `clearCache()` (purge loi 25).
final class PlexPersonProfileService: PlexPersonProfiling, @unchecked Sendable {
    private let api: PlexPeopleAPI
    private let accountToken: @Sendable () -> String?
    private let optedIn: @Sendable () -> Bool

    private let lock = NSLock()
    private var cache: [String: PlexPersonProfile] = [:]
    private static let cacheLimit = 64

    /// - `accountToken` : lecture Keychain **à la demande** du jeton de compte (jamais gardé en propriété).
    /// - `optedIn` : lecture de la case des Réglages (à chaque appel : révocation immédiate).
    init(api: PlexPeopleAPI,
         accountToken: @escaping @Sendable () -> String?,
         optedIn: @escaping @Sendable () -> Bool = { PlexActorMetadataOptIn.isOn() }) {
        self.api = api
        self.accountToken = accountToken
        self.optedIn = optedIn
    }

    var isEnabled: Bool {
        guard optedIn() else { return false }
        return (accountToken() ?? "").isEmpty == false
    }

    func profile(tagKey: String) async -> PlexPersonProfile? {
        guard PlexPeopleAPI.isValidTagKey(tagKey) else { return nil }
        // Case décochée OU jeton de compte absent/oublié : aucun appel, et on ne garde rien en mémoire.
        guard optedIn(), let token = accountToken(), !token.isEmpty else {
            clearCache()
            return nil
        }
        if let hit = cached(tagKey) { return hit }
        let startedAt = generationValue()
        guard let found = await api.person(tagKey: tagKey, accountToken: token) else { return nil }
        // Si le cache a été vidé pendant l'appel (purge, changement de compte), on n'y réinsère rien.
        if generationValue() == startedAt { store(found, for: tagKey) }
        return found
    }

    /// Vide le cache mémoire (purge loi 25, changement de compte/serveur, case décochée, jeton oublié).
    func clearCache() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
        generation &+= 1
    }

    private var generation = 0
    private func generationValue() -> Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    // Sections synchrones (NSLock interdit en contexte async).
    private func cached(_ key: String) -> PlexPersonProfile? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    private func store(_ profile: PlexPersonProfile, for key: String) {
        lock.lock(); defer { lock.unlock() }
        if cache.count >= Self.cacheLimit { cache.removeAll() }
        cache[key] = profile
    }
}
