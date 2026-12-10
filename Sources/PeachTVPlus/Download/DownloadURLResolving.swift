import Foundation

/// Résolution **source-neutre** d'un téléchargement : à partir d'un `DownloadRecord` (URL
/// **masquée** persistée), produit l'URL réelle (secret réinjecté **en mémoire**, juste avant le
/// transfert) ou `nil` si le secret est indisponible / si le garde-fou d'hôte refuse.
/// `DownloadManager` ne connaît que cette abstraction ; chaque source fournit la sienne.
protocol DownloadURLResolving {
    func resolve(_ record: DownloadRecord) -> URL?
}

/// Closure ⇒ résolveur (pratique pour l'injection et les tests).
struct ClosureDownloadResolver: DownloadURLResolving {
    let body: (DownloadRecord) -> URL?
    func resolve(_ record: DownloadRecord) -> URL? { body(record) }
}

/// Xtream : réinjecte `__cred__` (identifiants de la liste `record.playlistId`) avec le
/// garde-fou d'hôte de `XtreamURLFactory.reinjectCredentials`. Comportement identique à l'ancien.
struct XtreamDownloadSource: DownloadURLResolving {
    let credentialsProvider: (_ playlistId: String) -> XtreamCredentials?

    func resolve(_ record: DownloadRecord) -> URL? {
        guard let creds = credentialsProvider(record.playlistId) else { return nil }
        return XtreamURLFactory.reinjectCredentials(into: record.maskedURL, credentials: creds)
    }
}

/// Plex : l'URL persistée est `PlexURLBuilder.mask(...)` (sans `X-Plex-Token`) ; le jeton est relu
/// du Keychain à la volée. `playlistId` = `"plex:<serverId>"`.
enum PlexDownloadSource {
    static let playlistPrefix = "plex:"

    static func playlistId(serverId: String) -> String { playlistPrefix + serverId }

    static func isPlex(playlistId: String) -> Bool { playlistId.hasPrefix(playlistPrefix) }

    static func serverId(from playlistId: String) -> String? {
        guard isPlex(playlistId: playlistId) else { return nil }
        let id = String(playlistId.dropFirst(playlistPrefix.count))
        return id.isEmpty ? nil : id
    }

    /// Forme **stockable** d'une URL de téléchargement (jeton retiré). À passer à `enqueue`.
    static func maskedURL(for downloadURL: URL) -> String { PlexURLBuilder.mask(downloadURL) }

    /// Réinjecte `X-Plex-Token`. `nil` si jeton absent/vide, URL illisible, schéma non http(s) ou —
    /// quand `server` est fourni — si schéma + hôte + port ne correspondent à AUCUN point d'accès connu du
    /// serveur : son adresse courante OU l'une de ses `connections` (l'adresse peut changer direct ↔ relais
    /// entre l'enfilage et la reprise). Garde-fou d'hôte : le jeton ne part JAMAIS vers un hôte hors de cette
    /// liste, ni en downgrade https → http (le schéma fait partie de la clé).
    static func resolve(record: DownloadRecord, token: String?, server: PlexServer? = nil) -> URL? {
        guard let token, !token.isEmpty else { return nil }
        if let server {
            guard let masked = URL(string: record.maskedURL),
                  let key = PlexConnection.endpointKey(masked),
                  allowedEndpointKeys(for: server).contains(key) else { return nil }
        }
        return PlexURLBuilder.reinject(record.maskedURL, token: token)
    }

    /// Points d'accès autorisés pour recevoir le jeton : adresse courante + `connections`.
    static func allowedEndpointKeys(for server: PlexServer) -> Set<String> {
        var keys = Set(server.connections.compactMap { PlexConnection.endpointKey($0.url) })
        if let current = PlexConnection.endpointKey(server.address) { keys.insert(current) }
        return keys
    }

    /// Direct-play seulement : on télécharge le fichier source tel quel (`download=1`, pas de
    /// transcodage). Éligible si la partie a une clé serveur exploitable.
    static func isDownloadable(part: PlexMediaPart) -> Bool {
        part.key.hasPrefix("/") && part.key.count > 1
    }

}

/// Résolveur Plex pour `DownloadManager` : retrouve serveur + jeton (Keychain) par `serverId`.
struct PlexDownloadResolver: DownloadURLResolving {
    let serverLookup: (_ serverId: String) -> PlexServer?
    let tokenLookup: (_ serverId: String) -> String?
    /// Consentement HTTP par hôte : `NSAllowsArbitraryLoads` étant actif, c'est la seule barrière avant
    /// d'envoyer le jeton en clair. `AppContainer` le fournit toujours ; `nil` = pas de contrôle
    /// (doublures de tests uniquement).
    var consent: CleartextConsent? = nil

    func resolve(_ record: DownloadRecord) -> URL? {
        guard let sid = PlexDownloadSource.serverId(from: record.playlistId),
              let server = serverLookup(sid),
              let url = PlexDownloadSource.resolve(record: record, token: tokenLookup(sid), server: server)
        else { return nil }
        if let consent, !consent.maySendCredentials(to: url) { return nil }   // consentement révoqué
        return url
    }
}

/// Aiguille vers la source du téléchargement d'après `playlistId` (`plex:` → Plex, sinon Xtream).
struct DownloadSourceRouter: DownloadURLResolving {
    let xtream: DownloadURLResolving
    let plex: DownloadURLResolving?

    func resolve(_ record: DownloadRecord) -> URL? {
        if PlexDownloadSource.isPlex(playlistId: record.playlistId) {
            return plex?.resolve(record)   // pas de résolveur Plex câblé ⇒ échec propre
        }
        return xtream.resolve(record)
    }
}
