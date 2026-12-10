import Foundation

/// DTO → modèles Plex. Pur, **sans crash** : tout élément incomplet est écarté, un conteneur
/// vide donne des tableaux vides (état « vide » côté UI, jamais de liste fantôme).
enum PlexMapping {

    // MARK: - Hubs / items

    static func hubs(_ dto: MediaContainerDTO) -> [PlexHub] {
        dto.hubs.compactMap { hub in
            let items = hub.metadata.compactMap(item)
            guard !items.isEmpty else { return nil }        // hub sans items : écarté
            let title = clean(hub.title) ?? ""
            guard let id = clean(hub.hubIdentifier) ?? clean(hub.key) ?? clean(hub.title) else { return nil }
            return PlexHub(id: id,
                           title: title,
                           style: hub.style?.lowercased() == "hero" ? .hero : .poster,
                           items: items)
        }
    }

    static func items(_ dto: MediaContainerDTO) -> [PlexItem] {
        dto.metadata.compactMap(item)
    }

    // MARK: - Bibliothèques (Films + Séries uniquement)

    static func libraries(_ dto: MediaContainerDTO) -> [PlexLibrary] {
        dto.directories.compactMap { d in
            guard let key = clean(d.key?.value), let title = clean(d.title) else { return nil }
            switch d.type?.lowercased() {
            case "movie": return PlexLibrary(id: key, title: title, type: .movie)
            case "show":  return PlexLibrary(id: key, title: title, type: .show)
            default:      return nil      // artist / photo / autres : hors périmètre
            }
        }
    }

    // MARK: - Détail

    static func seasons(_ dto: MediaContainerDTO) -> [PlexSeason] {
        dto.metadata.compactMap { m in
            guard itemType(m.type) == .season,
                  let key = clean(m.ratingKey?.value) else { return nil }
            let index = m.index?.intValue ?? 0
            return PlexSeason(ratingKey: key,
                              index: index,
                              title: clean(m.title) ?? "",
                              thumbPath: path(m.thumb),
                              episodeCount: m.leafCount?.intValue)
        }
    }

    static func episodes(_ dto: MediaContainerDTO) -> [PlexEpisode] {
        dto.metadata.compactMap { m in
            guard itemType(m.type) == .episode,
                  let key = clean(m.ratingKey?.value) else { return nil }
            return PlexEpisode(ratingKey: key,
                               index: m.index?.intValue ?? 0,
                               title: clean(m.title) ?? "",
                               durationMs: m.duration?.intValue,
                               viewOffsetMs: m.viewOffset?.intValue,
                               thumbPath: path(m.thumb),
                               viewCount: m.viewCount?.intValue)
        }
    }

    /// Distribution du **premier** élément du conteneur (réponse `/library/metadata/<id>`).
    static func cast(_ dto: MediaContainerDTO) -> [PlexPerson] {
        guard let first = dto.metadata.first else { return [] }
        return first.roles.compactMap { t in
            guard let name = clean(t.tag), let key = tagKey(t) else { return nil }
            return PlexPerson(tagKey: key, tag: name, role: clean(t.role), thumbPath: path(t.thumb),
                              metadataKey: clean(t.tagKey),
                              remoteThumb: PlexRemoteImagePolicy.accept(t.thumb))
        }
    }

    /// Premier fichier (Media/Part) du premier élément — source du direct play / téléchargement.
    static func firstPart(_ dto: MediaContainerDTO) -> PlexMediaPart? {
        guard let first = dto.metadata.first else { return nil }
        for media in first.media {
            for part in media.parts {
                if let key = path(part.key) {
                    return PlexMediaPart(key: key, container: clean(part.container) ?? clean(media.container))
                }
            }
        }
        return nil
    }

    // MARK: - Serveurs plex.tv

    static func servers(_ dto: ResourcesDTO) -> [PlexServer] {
        dto.devices.compactMap { device in
            guard device.provides?.lowercased().contains("server") == true,
                  let id = clean(device.clientIdentifier),
                  let name = clean(device.name),
                  let chosen = bestConnection(device.connections) else { return nil }
            return PlexServer(id: id, name: name, address: chosen.url, isLocal: chosen.local,
                              connections: orderedConnections(device.connections))
        }
    }

    /// Connexions candidates **valides**, dédoublonnées et triées par préférence :
    /// locale > directe `.plex.direct` > autre directe > relais (ordre d'origine conservé à rang égal).
    /// Les relais ne sont acceptés qu'en https ; les URL http non-relais restent permises (le consentement
    /// HTTP est vérifié ailleurs, avant tout envoi). Pur, testable.
    static func orderedConnections(_ connections: [ConnectionDTO]) -> [PlexConnection] {
        var indexByKey: [String: Int] = [:]
        var unique: [PlexConnection] = []
        for c in validConnections(connections) {
            guard let key = PlexConnection.endpointKey(c.url) else { continue }
            if let i = indexByKey[key] {
                // Même point d'accès annoncé deux fois : on garde la 1re entrée, en retenant « locale ».
                if c.isLocal, !unique[i].isRelay, !c.isRelay, !unique[i].isLocal {
                    unique[i] = PlexConnection(url: unique[i].url, isLocal: true, isRelay: false)
                }
            } else {
                indexByKey[key] = unique.count
                unique.append(c)
            }
        }
        return unique.enumerated()
            .sorted { a, b in
                let ra = connectionRank(a.element), rb = connectionRank(b.element)
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }

    private static func connectionRank(_ c: PlexConnection) -> Int {
        if c.isRelay { return 3 }
        if c.isLocal { return 0 }
        if c.url.host?.lowercased().hasSuffix(".plex.direct") == true { return 1 }
        return 2
    }

    /// URI exploitables : http(s) avec hôte, sans identifiants intégrés, relais en https uniquement.
    private static func validConnections(_ connections: [ConnectionDTO]) -> [PlexConnection] {
        connections.compactMap { c -> PlexConnection? in
            guard let raw = c.uri, let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false,
                  url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else { return nil }   // URL nue : aucun jeton embarquable
            let relay = c.relay ?? false
            if relay && scheme != "https" { return nil }      // relais : https uniquement
            return PlexConnection(url: url, isLocal: c.local ?? false, isRelay: relay)
        }
    }

    /// Jeton d'accès par identifiant de serveur (ressources plex.tv). Valeurs secrètes.
    static func accessTokens(_ dto: ResourcesDTO) -> [String: String] {
        var out: [String: String] = [:]
        for device in dto.devices {
            if let id = clean(device.clientIdentifier), let token = clean(device.accessToken) {
                out[id] = token
            }
        }
        return out
    }

    /// Valeur INITIALE de `address` : connexion directe locale, puis directe distante, puis relais
    /// (non sondée ; le résolveur `PlexConnectionResolver` affinera plus tard).
    private static func bestConnection(_ connections: [ConnectionDTO]) -> (url: URL, local: Bool)? {
        let valid = validConnections(connections)
        let best = valid.first { !$0.isRelay && $0.isLocal }
            ?? valid.first { !$0.isRelay }
            ?? valid.first
        return best.map { (url: $0.url, local: $0.isLocal) }
    }

    // MARK: - Helpers

    private static func item(_ m: MetadatumDTO) -> PlexItem? {
        guard let key = clean(m.ratingKey?.value),
              let type = itemType(m.type),
              let title = clean(m.title) else { return nil }
        return PlexItem(ratingKey: key,
                        type: type,
                        title: title,
                        year: m.year?.intValue,
                        thumbPath: path(m.thumb),
                        artPath: path(m.art),
                        durationMs: m.duration?.intValue,
                        viewOffsetMs: m.viewOffset?.intValue,
                        viewCount: m.viewCount?.intValue,
                        summary: clean(m.summary),
                        rating: m.rating?.doubleValue)
    }

    private static func itemType(_ raw: String?) -> PlexItemType? {
        switch raw?.lowercased() {
        case "movie":   return .movie
        case "show":    return .show
        case "season":  return .season
        case "episode": return .episode
        default:        return nil
        }
    }

    /// Clé de filtre acteur : valeur de `filter=actor=<id>` sinon `id` du tag.
    private static func tagKey(_ t: TagDTO) -> String? {
        if let filter = t.filter, let range = filter.range(of: "actor=") {
            let value = filter[range.upperBound...].prefix { $0 != "&" }
            if !value.isEmpty { return String(value) }
        }
        return clean(t.id?.value)
    }

    /// Chaîne non vide (après trim), sinon `nil`.
    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Chemin relatif serveur uniquement (commence par « / », pas « // ») : on refuse toute URL
    /// absolue renvoyée par un serveur hostile.
    private static func path(_ s: String?) -> String? {
        guard let p = clean(s), p.hasPrefix("/"), !p.hasPrefix("//") else { return nil }
        return p
    }
}
