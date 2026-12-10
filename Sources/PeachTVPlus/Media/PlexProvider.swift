import Foundation

/// Source Plex : orchestre `PlexAPI` + `PlexMapping`. Deux visages :
/// - `MediaProvider` (navigation **à plat**, conformité au contrat commun) ;
/// - API **riche** (hubs, bibliothèques, fiches, recherche, titres d'un acteur) consommée par l'UI Plex.
///
/// Les méthodes riches **lèvent** les `PlexError` (notamment `.tokenExpired`, Review Focus #3) pour
/// que l'UI distingue « vide » de « panne » ; un conteneur vide donne simplement des tableaux vides.
/// Aucune URL produite ici ne doit être persistée ni journalisée (jeton en query).
final class PlexProvider: MediaProvider, @unchecked Sendable {
    private let api: PlexAPIProtocol
    private let builder: PlexURLBuilder
    private let token: String

    /// `MediaProvider.resolveStreamURL` est **synchrone** alors qu'une URL Plex exige un appel
    /// réseau (metadata → Part) : on mémorise la clé du fichier à la première résolution asynchrone.
    private let lock = NSLock()
    private var partKeys: [String: String] = [:]   // ratingKey → Media/Part/key (chemin, sans jeton)

    init(api: PlexAPIProtocol, builder: PlexURLBuilder, token: String) {
        self.api = api
        self.builder = builder
        self.token = token
    }

    // MARK: - MediaProvider (à plat)

    /// Éléments lisibles des hubs d'accueil (films/épisodes), dédoublonnés. Panne → liste vide.
    func listItems() async -> [MediaItem] {
        guard let hubs = try? await homeHubs() else { return [] }
        var seen = Set<String>()
        return hubs.flatMap(\.items).compactMap { item in
            guard item.type == .movie || item.type == .episode,
                  seen.insert(item.ratingKey).inserted else { return nil }
            return MediaItem(id: item.ratingKey,
                             title: item.title,
                             subtitle: item.year.map(String.init),
                             duration: item.durationMs.map { TimeInterval($0) / 1000 })
        }
    }

    /// URL lisible **si** déjà résolue via `streamURL(for:)` / `downloadPartURL(for:)` ; sinon `nil`
    /// (une résolution réseau ne peut pas se faire de façon synchrone).
    func resolveStreamURL(_ item: MediaItem) -> URL? {
        lock.lock()
        let key = partKeys[item.id]
        lock.unlock()
        return key.map { builder.downloadPart(partKey: $0) }
    }

    // MARK: - Accueil / bibliothèques

    func homeHubs() async throws -> [PlexHub] {
        PlexMapping.hubs(try await api.hubs())
    }

    func libraries() async throws -> [PlexLibrary] {
        PlexMapping.libraries(try await api.librarySections())
    }

    func libraryItems(_ library: PlexLibrary, sort: PlexSort?, unwatchedOnly: Bool) async throws -> [PlexItem] {
        PlexMapping.items(try await api.items(sectionKey: library.id, sort: sort, unwatchedOnly: unwatchedOnly))
    }

    /// Page de bibliothèque. `rawCount` = éléments **bruts** renvoyés par le serveur (avant que le
    /// mapping n'écarte les types hors périmètre) : sert à savoir s'il reste des pages.
    func libraryPage(_ library: PlexLibrary, sort: PlexSort?, unwatchedOnly: Bool,
                     offset: Int, limit: Int) async throws -> PlexItemPage {
        let dto = try await api.items(sectionKey: library.id, sort: sort, unwatchedOnly: unwatchedOnly,
                                      offset: offset, limit: limit)
        return PlexItemPage(items: PlexMapping.items(dto), rawCount: dto.metadata.count)
    }

    // MARK: - Fiches

    func movieDetail(ratingKey: String) async throws -> (item: PlexItem, cast: [PlexPerson])? {
        let dto = try await api.metadata(ratingKey: ratingKey)
        guard let item = PlexMapping.items(dto).first else { return nil }
        return (item, PlexMapping.cast(dto))
    }

    func seriesDetail(ratingKey: String) async throws -> (item: PlexItem, seasons: [PlexSeason])? {
        let dto = try await api.metadata(ratingKey: ratingKey)
        guard let item = PlexMapping.items(dto).first else { return nil }
        let seasons = PlexMapping.seasons(try await api.children(ratingKey: ratingKey))
        return (item, seasons)
    }

    func episodes(seasonRatingKey: String) async throws -> [PlexEpisode] {
        PlexMapping.episodes(try await api.children(ratingKey: seasonRatingKey))
    }

    // MARK: - Recherche / acteur

    /// Films et séries trouvés (autres types ignorés), dédoublonnés par `ratingKey`.
    func search(_ q: String) async throws -> (movies: [PlexItem], shows: [PlexItem]) {
        let dto = try await api.search(q)
        let all = PlexMapping.hubs(dto).flatMap(\.items) + PlexMapping.items(dto)
        var seen = Set<String>()
        var movies: [PlexItem] = []
        var shows: [PlexItem] = []
        for item in all where seen.insert(item.ratingKey).inserted {
            switch item.type {
            case .movie: movies.append(item)
            case .show:  shows.append(item)
            default:     break
            }
        }
        return (movies, shows)
    }

    /// Plafond de titres d'un acteur **par bibliothèque** (aligné Android : 200).
    static let actorTitlesPerLibraryCap = 200

    /// Titres d'un acteur : une requête `?actor=<tagKey>` **par bibliothèque**, **en parallèle**, plafonnée à
    /// 200 titres par bibliothèque. Fusion dans l'ordre des bibliothèques, dédoublonnage par `ratingKey`, puis
    /// tri par **année décroissante** (sans année en dernier, ordre d'origine conservé à égalité). Une
    /// bibliothèque en panne est ignorée, sauf jeton expiré (remonté) — les autres restent affichables.
    func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async throws -> [PlexItem] {
        let cap = Self.actorTitlesPerLibraryCap
        let results: [Int: [PlexItem]] = try await withThrowingTaskGroup(of: (Int, [PlexItem]?).self) { group in
            for (index, library) in libraries.enumerated() {
                group.addTask {
                    do {
                        let dto = try await self.api.actorTitles(sectionKey: library.id, tagKey: person.tagKey)
                        return (index, Array(PlexMapping.items(dto).prefix(cap)))
                    } catch PlexError.tokenExpired {
                        throw PlexError.tokenExpired
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (index, nil)       // bibliothèque en panne : ignorée
                    }
                }
            }
            var out: [Int: [PlexItem]] = [:]
            for try await (index, items) in group {
                if let items { out[index] = items }
            }
            return out
        }
        var seen = Set<String>()
        var merged: [PlexItem] = []
        for index in libraries.indices {
            for item in results[index] ?? [] where seen.insert(item.ratingKey).inserted {
                merged.append(item)
            }
        }
        return Self.sortedByYearDescending(merged)
    }

    /// Tri stable par année décroissante ; sans année = en dernier. Pur (testé).
    static func sortedByYearDescending(_ items: [PlexItem]) -> [PlexItem] {
        items.enumerated().sorted { l, r in
            switch (l.element.year, r.element.year) {
            case let (a?, b?) where a != b: return a > b
            case (nil, _?):                 return false
            case (_?, nil):                 return true
            default:                        return l.offset < r.offset
            }
        }.map(\.element)
    }

    /// Distribution d'une série (rôles de `/library/metadata/<id>`), meilleur effort côté UI.
    func seriesCast(ratingKey: String) async throws -> [PlexPerson] {
        PlexMapping.cast(try await api.metadata(ratingKey: ratingKey))
    }

    // MARK: - Lecture / téléchargement (direct play)

    /// URL de lecture directe (éphémère, avec jeton). `nil` si l'élément n'a aucun fichier.
    func streamURL(for item: PlexItem) async throws -> URL? {
        try await partURL(for: item)?.url
    }

    /// URL du fichier source pour le téléchargement (éphémère : à masquer via `PlexURLBuilder.mask`
    /// avant tout stockage). `nil` si aucun fichier.
    func downloadPartURL(for item: PlexItem) async throws -> URL? {
        try await partURL(for: item)?.url
    }

    /// Fichier source (clé + conteneur) — sert au choix du moteur (`PlexEngineChoice`).
    func mediaPart(for item: PlexItem) async throws -> PlexMediaPart? {
        try await partURL(for: item)?.part
    }

    /// Image redimensionnée par le serveur (URL éphémère avec jeton : à passer au chargeur d'images,
    /// jamais à un log ni au stockage).
    func imageURL(path: String, width: Int, height: Int) -> URL {
        builder.image(path: path, width: width, height: height)
    }

    /// Nouveau rapporteur de progression (`/:/timeline`) lié à ce serveur. Un rapporteur par fiche /
    /// lecture : le throttle `.playing` est par élément et en mémoire.
    func makeProgressReporter() -> PlexProgressReporting {
        PlexProgressReporter(api: api)
    }

    // MARK: - Interne

    private func partURL(for item: PlexItem) async throws -> (url: URL, part: PlexMediaPart)? {
        let dto = try await api.metadata(ratingKey: item.ratingKey)
        guard let part = PlexMapping.firstPart(dto) else { return nil }
        remember(partKey: part.key, for: item.ratingKey)
        return (builder.downloadPart(partKey: part.key), part)
    }

    /// Section **synchrone** : `NSLock.lock()` est interdit (`noasync`) dans un contexte `async`.
    private func remember(partKey: String, for ratingKey: String) {
        lock.lock()
        partKeys[ratingKey] = partKey
        lock.unlock()
    }
}
