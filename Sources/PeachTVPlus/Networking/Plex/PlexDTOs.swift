import Foundation

// DTOs `Codable` du JSON Plex (`Accept: application/json`). Décodage **tolérant par élément**
// (motif `FailableDecodable` de `XtreamAPI`) : un objet illisible est ignoré, jamais un échec
// global. Les nombres arrivent tantôt en Int tantôt en String selon la version du serveur →
// `FlexibleString`. Contenu serveur = donnée hostile.

/// Décode un tableau de façon tolérante (absent / mal typé → `[]`, élément illisible → ignoré).
private func decodeLossy<T: Decodable, K: CodingKey>(
    _ container: KeyedDecodingContainer<K>, _ key: K
) -> [T] {
    guard let wrapped = try? container.decodeIfPresent([FailableDecodable<T>].self, forKey: key) else {
        return []
    }
    return wrapped.compactMap(\.base)
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Enveloppe `{"MediaContainer": {...}}`. Un conteneur absent ou vide donne des tableaux vides.
struct MediaContainerDTO: Decodable {
    let metadata: [MetadatumDTO]
    let hubs: [HubDTO]
    let directories: [DirectoryDTO]

    init(metadata: [MetadatumDTO] = [], hubs: [HubDTO] = [], directories: [DirectoryDTO] = []) {
        self.metadata = metadata
        self.hubs = hubs
        self.directories = directories
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: AnyKey.self)
        guard root.contains(AnyKey("MediaContainer")),
              (try? root.decodeNil(forKey: AnyKey("MediaContainer"))) == false else {
            self.init()
            return
        }
        let c = try root.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("MediaContainer"))
        self.init(metadata: decodeLossy(c, AnyKey("Metadata")),
                  hubs: decodeLossy(c, AnyKey("Hub")),
                  directories: decodeLossy(c, AnyKey("Directory")))
    }
}

struct MetadatumDTO: Decodable {
    let ratingKey: FlexibleString?
    let type: String?
    let title: String?
    let year: FlexibleString?
    let thumb: String?
    let art: String?
    let duration: FlexibleString?
    let viewOffset: FlexibleString?
    let viewCount: FlexibleString?
    let summary: String?
    let rating: FlexibleString?
    let index: FlexibleString?
    let leafCount: FlexibleString?
    let roles: [TagDTO]
    let media: [MediaDTO]

    private enum CodingKeys: String, CodingKey {
        case ratingKey, type, title, year, thumb, art, duration, viewOffset, viewCount
        case summary, rating, index, leafCount
        case roles = "Role"
        case media = "Media"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ratingKey = try? c.decodeIfPresent(FlexibleString.self, forKey: .ratingKey)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        year = try? c.decodeIfPresent(FlexibleString.self, forKey: .year)
        thumb = try? c.decodeIfPresent(String.self, forKey: .thumb)
        art = try? c.decodeIfPresent(String.self, forKey: .art)
        duration = try? c.decodeIfPresent(FlexibleString.self, forKey: .duration)
        viewOffset = try? c.decodeIfPresent(FlexibleString.self, forKey: .viewOffset)
        viewCount = try? c.decodeIfPresent(FlexibleString.self, forKey: .viewCount)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        rating = try? c.decodeIfPresent(FlexibleString.self, forKey: .rating)
        index = try? c.decodeIfPresent(FlexibleString.self, forKey: .index)
        leafCount = try? c.decodeIfPresent(FlexibleString.self, forKey: .leafCount)
        roles = decodeLossy(c, .roles)
        media = decodeLossy(c, .media)
    }
}

struct HubDTO: Decodable {
    let hubIdentifier: String?
    let key: String?
    let title: String?
    let style: String?
    let metadata: [MetadatumDTO]

    private enum CodingKeys: String, CodingKey {
        case hubIdentifier, key, title, style
        case metadata = "Metadata"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hubIdentifier = try? c.decodeIfPresent(String.self, forKey: .hubIdentifier)
        key = try? c.decodeIfPresent(String.self, forKey: .key)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        style = try? c.decodeIfPresent(String.self, forKey: .style)
        metadata = decodeLossy(c, .metadata)
    }
}

/// Section de bibliothèque (`/library/sections` → `Directory`).
struct DirectoryDTO: Decodable {
    let key: FlexibleString?
    let title: String?
    let type: String?
}

/// Tag (acteur) : `id` numérique du tag, `filter` du type `actor=12345`, `role` = personnage.
struct TagDTO: Decodable {
    let id: FlexibleString?
    let tag: String?
    let role: String?
    let thumb: String?
    let filter: String?
    /// Identifiant de la personne dans le service de métadonnées Plex (≠ `id` du tag local). Contenu
    /// serveur = hostile : validé (`PlexPeopleAPI.isValidTagKey`) avant tout usage.
    let tagKey: String?
}

struct MediaDTO: Decodable {
    let container: String?
    let parts: [PartDTO]

    private enum CodingKeys: String, CodingKey {
        case container
        case parts = "Part"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        container = try? c.decodeIfPresent(String.self, forKey: .container)
        parts = decodeLossy(c, .parts)
    }
}

struct PartDTO: Decodable {
    let key: String?
    let container: String?
}

// MARK: - plex.tv (découverte optionnelle)

/// Réponse `https://plex.tv/api/v2/resources` : tableau racine d'appareils.
struct ResourcesDTO: Decodable {
    let devices: [DeviceDTO]

    init(devices: [DeviceDTO] = []) { self.devices = devices }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let wrapped = (try? c.decode([FailableDecodable<DeviceDTO>].self)) ?? []
        devices = wrapped.compactMap(\.base)
    }
}

struct DeviceDTO: Decodable {
    let name: String?
    let clientIdentifier: String?
    let provides: String?
    /// Jeton d'accès propre à cette ressource (secret : jamais logué, jamais affiché).
    let accessToken: String?
    let connections: [ConnectionDTO]

    private enum CodingKeys: String, CodingKey {
        case name, clientIdentifier, provides, connections, accessToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try? c.decodeIfPresent(String.self, forKey: .accessToken)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        clientIdentifier = try? c.decodeIfPresent(String.self, forKey: .clientIdentifier)
        provides = try? c.decodeIfPresent(String.self, forKey: .provides)
        connections = decodeLossy(c, .connections)
    }
}

struct ConnectionDTO: Decodable {
    let uri: String?
    let local: Bool?
    let relay: Bool?
    /// Champ JSON `protocol` (« http » / « https »). Informatif : le schéma de l'URI fait foi.
    let proto: String?

    private enum CodingKeys: String, CodingKey {
        case uri, local, relay
        case proto = "protocol"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uri = try? c.decodeIfPresent(String.self, forKey: .uri)
        local = try? c.decodeIfPresent(Bool.self, forKey: .local)
        relay = try? c.decodeIfPresent(Bool.self, forKey: .relay)
        proto = try? c.decodeIfPresent(String.self, forKey: .proto)
    }

    init(uri: String?, local: Bool? = nil, relay: Bool? = nil, proto: String? = nil) {
        self.uri = uri
        self.local = local
        self.relay = relay
        self.proto = proto
    }
}

// MARK: - Service de métadonnées (discover.provider.plex.tv, fiche acteur)

/// Personne renvoyée par `/library/people/<tagKey>`. Tous les champs sont optionnels et tolérants
/// (un champ mal typé est ignoré, jamais un échec global). Données tierces = hostiles.
struct PlexPersonDTO: Decodable {
    let title: String?
    let thumb: String?
    let summary: String?
    let birthday: String?
    let deathday: String?

    private enum CodingKeys: String, CodingKey { case title, thumb, summary, birthday, deathday }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        thumb = try? c.decodeIfPresent(String.self, forKey: .thumb)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        birthday = try? c.decodeIfPresent(String.self, forKey: .birthday)
        deathday = try? c.decodeIfPresent(String.self, forKey: .deathday)
    }
}

/// Enveloppe `{"MediaContainer": {"Metadata": [ {...} ]}}` : on ne garde que la première personne.
struct PlexPersonEnvelopeDTO: Decodable {
    let person: PlexPersonDTO?

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: AnyKey.self)
        guard root.contains(AnyKey("MediaContainer")),
              (try? root.decodeNil(forKey: AnyKey("MediaContainer"))) == false,
              let c = try? root.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("MediaContainer")) else {
            person = nil
            return
        }
        let list: [PlexPersonDTO] = decodeLossy(c, AnyKey("Metadata"))
        person = list.first
    }
}
