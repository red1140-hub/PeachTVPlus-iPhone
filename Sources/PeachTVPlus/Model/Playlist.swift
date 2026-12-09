import Foundation

/// Type de source d'une liste de lecture.
enum PlaylistKind: String, Codable, Equatable, Hashable {
    case xtream
    case m3u
}

/// Une liste de lecture = un abonnement Xtream **ou** un lien M3U. L'app en gère **plusieurs** ;
/// une seule est « active » à la fois (voir `XtreamRepository`). L'`id` Xtream est déterministe
/// (dérivé de serveur+utilisateur) pour détecter les doublons à l'ajout ; l'`id` M3U est un UUID
/// **persisté** (jamais dérivé du lien).
///
/// Pour une liste M3U, `credentials` n'est qu'un **gabarit d'affichage** (origine, hôte, mot de
/// passe vide) : le code Xtream ne doit jamais l'utiliser pour appeler une API — voir
/// `XtreamRepository.activeCredentials` (nil pour M3U). Le lien (`m3uURL`) est un **secret** :
/// il n'apparaît dans aucune description et l'UI ne le lit jamais.
struct Playlist: Identifiable, Equatable, Hashable {
    let id: String
    let credentials: XtreamCredentials
    let kind: PlaylistKind
    /// **SECRET** (jeton possible). Présent seulement pour `kind == .m3u`.
    let m3uURL: String?

    /// Nom affiché par défaut = hôte du serveur (l'utilisateur pourra renommer en M5).
    var displayName: String { credentials.host ?? credentials.serverUrl }

    /// `scheme://hôte[:port]` affichable (jamais le chemin ni la query).
    var originLabel: String { credentials.serverUrl }

    init(credentials: XtreamCredentials) {
        self.credentials = credentials
        self.id = Playlist.makeId(for: credentials)
        self.kind = .xtream
        self.m3uURL = nil
    }

    /// Liste M3U. `link` doit déjà être normalisé (`M3uLink.normalize`). `nil` si l'origine
    /// n'est pas déductible. `id` fourni = restauration depuis le Keychain ; sinon UUID neuf.
    init?(m3uLink link: String, id: String? = nil) {
        guard let origin = M3uLink.origin(link), let host = M3uLink.host(link) else { return nil }
        self.credentials = XtreamCredentials(serverUrl: origin, username: host, password: "")
        self.id = id ?? ("m3u-" + UUID().uuidString)
        self.kind = .m3u
        self.m3uURL = link
    }

    /// Id stable pour un couple (serveur, utilisateur) — insensible à la casse de l'hôte.
    /// Hash FNV-1a **déterministe** (contrairement à `String.hashValue`, aléatoire par
    /// processus) : l'id reste identique d'un lancement à l'autre → clé de persistance
    /// fiable pour l'isolation `playlistId` en M2.
    static func makeId(for c: XtreamCredentials) -> String {
        let key = "\(c.serverUrl.lowercased())|\(c.username)"
        var hash: UInt64 = 1469598103934665603      // FNV-1a offset basis
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211            // FNV prime
        }
        return String(hash, radix: 16)
    }
}

extension Playlist: CustomStringConvertible, CustomDebugStringConvertible {
    /// Masque le lien M3U (secret) ; `credentials.description` masque déjà le mot de passe.
    var description: String {
        "Playlist(id=\(id), kind=\(kind.rawValue), server=\(credentials.serverUrl), m3uURL=\(m3uURL == nil ? "nil" : "***"))"
    }
    var debugDescription: String { description }
}

/// État persistant du gestionnaire de listes (sérialisé en M2 dans le Keychain).
struct PlaylistState: Equatable {
    var activeId: String?
    var items: [Playlist]

    static let empty = PlaylistState(activeId: nil, items: [])

    var active: Playlist? { items.first { $0.id == activeId } }
}
