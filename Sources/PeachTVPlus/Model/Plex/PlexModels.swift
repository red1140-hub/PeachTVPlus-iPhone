import Foundation

// Modèles **riches** du module Plex (le `MediaProvider` à plat ne suffit pas : seule la lecture
// reste agnostique). Valeurs pures, sans jeton : le jeton d'un serveur vit uniquement en Keychain
// (`PlexCredentialStore`). Tout contenu issu du serveur est une donnée hostile (affichée, jamais
// interprétée).

/// Un serveur Plex enregistré. **Le jeton n'est PAS dans le modèle** (Keychain).
struct PlexServer: Identifiable, Equatable {
    let id: String          // machineIdentifier / identifiant stable choisi à l'ajout
    var name: String
    var address: URL        // base : http(s)://hôte:port (plex.direct = certificat valide)
    var isLocal: Bool
}

enum PlexLibraryKind: Equatable {
    case movie
    case show
}

struct PlexLibrary: Identifiable, Equatable {
    let id: String          // clé de section (`key` de la Directory)
    let title: String
    let type: PlexLibraryKind
}

enum PlexHubStyle: Equatable {
    case hero
    case poster
}

enum PlexItemType: Equatable {
    case movie
    case show
    case season
    case episode
}

struct PlexItem: Identifiable, Equatable {
    let ratingKey: String
    let type: PlexItemType
    let title: String
    let year: Int?
    let thumbPath: String?      // chemin relatif serveur (jamais d'URL avec jeton)
    let artPath: String?
    let durationMs: Int?
    let viewOffsetMs: Int?
    let viewCount: Int?
    let summary: String?
    let rating: Double?

    var id: String { ratingKey }
    var isWatched: Bool { (viewCount ?? 0) > 0 }
}

struct PlexHub: Identifiable, Equatable {
    let id: String
    let title: String
    let style: PlexHubStyle
    let items: [PlexItem]
}

struct PlexSeason: Identifiable, Equatable {
    let ratingKey: String
    let index: Int
    let title: String
    let thumbPath: String?
    var episodeCount: Int? = nil

    var id: String { ratingKey }
}

struct PlexEpisode: Identifiable, Equatable {
    let ratingKey: String
    let index: Int
    let title: String
    let durationMs: Int?
    let viewOffsetMs: Int?
    let thumbPath: String?
    /// Nombre de lectures complètes côté serveur (repère « vu »). Valeur par défaut : init existants inchangés.
    var viewCount: Int? = nil

    var id: String { ratingKey }
}

struct PlexPerson: Identifiable, Equatable {
    let tagKey: String          // identifiant du tag (filtre `?actor=<tagKey>`)
    let tag: String             // nom de l'acteur
    let role: String?           // personnage
    let thumbPath: String?
    /// Identifiant de la personne dans le service de métadonnées Plex (JSON `tagKey`). Valeur par défaut :
    /// les `init` existants (tests) restent valides. Non validé ici : `PlexPeopleAPI` le valide.
    var metadataKey: String? = nil
    /// Photo **absolue** annoncée par le serveur, déjà filtrée par `PlexRemoteImagePolicy` (https plex.tv).
    var remoteThumb: URL? = nil

    var id: String { tagKey }
}

/// Profil enrichi d'une personne (bio + dates + photo), issu du service de métadonnées Plex. **Mémoire
/// seulement** : jamais persisté (ni GRDB, ni fichier, ni UserDefaults). Textes = données hostiles.
struct PlexPersonProfile: Equatable, Sendable {
    var name: String?
    var thumbURL: URL?
    var summary: String?
    var birthday: Date?
    var deathday: Date?
}

/// Fichier source d'un média (direct play / téléchargement). `key` = chemin relatif serveur.
struct PlexMediaPart: Equatable {
    let key: String
    let container: String?      // mkv / mp4… (choix du moteur)
}
