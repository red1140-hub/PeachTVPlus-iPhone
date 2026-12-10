import Foundation

enum PlexSort: Equatable {
    case titleAsc
    case year
    case addedAt

    /// Tri à l'ouverture d'une bibliothèque : « Ajout récent » (aligné Android v1.21,
    /// `PlexViewModel.sort = PlexSort.ADDED`).
    static let defaultSort: PlexSort = .addedAt

    /// Valeur du paramètre `sort` Plex.
    var queryValue: String {
        switch self {
        case .titleAsc: return "titleSort:asc"
        case .year:     return "year:desc"
        case .addedAt:  return "addedAt:desc"
        }
    }
}

/// État de lecture rapporté à `/:/timeline`.
enum PlexPlaybackState: String, Equatable {
    case playing
    case paused
    case stopped
}

/// Fabrique d'URLs Plex. Le jeton est ajouté en **query-param** `X-Plex-Token` à chaque URL
/// produite — ces URLs sont **éphémères** : ne jamais les persister ni les journaliser. Pour
/// stocker une URL (téléchargement, position), passer par `mask` (retire le jeton) puis
/// `reinject` à la volée. L'URL part de `server.address` telle quelle : aucun contournement de
/// certificat (pas de TrustAll) — un hôte `plex.direct` a un certificat valide.
struct PlexURLBuilder {
    static let tokenParameter = "X-Plex-Token"

    let server: PlexServer
    let token: String

    init(server: PlexServer, token: String) {
        self.server = server
        self.token = token
    }

    // MARK: - Endpoints

    func hubs() -> URL {
        make(["hubs"])
    }

    func librarySections() -> URL {
        make(["library", "sections"])
    }

    /// `offset`/`limit` (optionnels) → pagination Plex `X-Plex-Container-Start` / `X-Plex-Container-Size`
    /// (acceptés en query-param). Sans eux, l'URL est identique à l'ancienne (rétro-compatible).
    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool,
               offset: Int? = nil, limit: Int? = nil) -> URL {
        var query: [(String, String)] = []
        if let sort { query.append(("sort", sort.queryValue)) }
        if unwatchedOnly { query.append(("unwatched", "1")) }
        if let offset { query.append(("X-Plex-Container-Start", String(max(0, offset)))) }
        if let limit { query.append(("X-Plex-Container-Size", String(max(1, limit)))) }
        return make(["library", "sections", sectionKey, "all"], query)
    }

    func metadata(ratingKey: String) -> URL {
        make(["library", "metadata", ratingKey])
    }

    func children(ratingKey: String) -> URL {
        make(["library", "metadata", ratingKey, "children"])
    }

    func search(_ query: String) -> URL {
        make(["hubs", "search"], [("query", query)])
    }

    /// `limit` (optionnel) → `X-Plex-Container-Size` : plafond côté serveur d'une filmographie.
    func actorTitles(sectionKey: String, tagKey: String, limit: Int? = nil) -> URL {
        var query: [(String, String)] = [("actor", tagKey)]
        if let limit { query.append(("X-Plex-Container-Size", String(max(1, limit)))) }
        return make(["library", "sections", sectionKey, "all"], query)
    }

    /// Image redimensionnée par le serveur (`/photo/:/transcode`). `path` = chemin relatif serveur.
    func image(path: String, width: Int, height: Int) -> URL {
        make(["photo", ":", "transcode"],
             [("width", String(width)), ("height", String(height)),
              ("minSize", "1"), ("upscale", "1"), ("url", path)])
    }

    /// Fichier source (direct play / téléchargement). `partKey` = `Media/Part/key`.
    func downloadPart(partKey: String) -> URL {
        let segments = partKey.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return make(segments, [("download", "1")])
    }

    func timeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) -> URL {
        make([":", "timeline"],
             [("ratingKey", ratingKey),
              ("key", "/library/metadata/\(ratingKey)"),
              ("identifier", "com.plexapp.plugins.library"),
              ("state", state.rawValue),
              ("time", String(max(0, timeMs))),
              ("duration", String(max(0, durationMs)))])
    }

    // MARK: - Masquage / réinjection du jeton

    /// Retire `X-Plex-Token` du query → URL **stockable** (téléchargement, position). Les autres
    /// paramètres sont conservés. En cas d'échec d'analyse, renvoie `""` (jamais l'URL brute).
    static func mask(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        comps.user = nil
        comps.password = nil
        stripToken(&comps)
        return comps.string ?? ""
    }

    /// Réajoute `X-Plex-Token` à une URL masquée. `nil` si le jeton est vide, l'URL illisible
    /// ou le schéma ≠ http/https.
    static func reinject(_ masked: String, token: String) -> URL? {
        guard !token.isEmpty,
              var comps = URLComponents(string: masked),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              comps.host?.isEmpty == false else { return nil }
        stripToken(&comps)
        var items = comps.percentEncodedQueryItems ?? []
        items.append(URLQueryItem(name: tokenParameter, value: encode(token)))
        comps.percentEncodedQueryItems = items
        return comps.url
    }

    // MARK: - Interne

    private static func stripToken(_ comps: inout URLComponents) {
        let kept = (comps.percentEncodedQueryItems ?? []).filter {
            $0.name.caseInsensitiveCompare(tokenParameter) != .orderedSame
        }
        comps.percentEncodedQueryItems = kept.isEmpty ? nil : kept
    }

    /// Construit l'URL à partir de `server.address` (schéma/hôte/port conservés tels quels).
    /// Segments et valeurs sont encodés strictement ; le jeton est ajouté en dernier.
    private func make(_ segments: [String], _ query: [(String, String)] = []) -> URL {
        guard var comps = URLComponents(url: server.address, resolvingAgainstBaseURL: false) else {
            return server.address
        }
        comps.user = nil
        comps.password = nil
        comps.fragment = nil
        let base = comps.percentEncodedPath.split(separator: "/").map(String.init)
        let encodedSegments = base + segments.map(Self.encodeSegment)
        comps.percentEncodedPath = "/" + encodedSegments.joined(separator: "/")

        var items = query.map { URLQueryItem(name: Self.encode($0.0), value: Self.encode($0.1)) }
        items.append(URLQueryItem(name: Self.tokenParameter, value: Self.encode(token)))
        comps.percentEncodedQueryItems = items
        return comps.url ?? server.address
    }

    private static let valueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static let segmentAllowed = valueAllowed.union(CharacterSet(charactersIn: ":"))

    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: valueAllowed) ?? ""
    }

    private static func encodeSegment(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? ""
    }
}

extension PlexURLBuilder: CustomStringConvertible {
    /// Description **sans jeton** (évite toute fuite si l'instance est interpolée dans un log).
    var description: String { "PlexURLBuilder(serveur: \(server.name))" }
}
