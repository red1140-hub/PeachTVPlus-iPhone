import Foundation

/// Billet d'une lecture de page en vol : l'offset demandé + la « génération » de la liste au
/// moment du départ. Si la liste a été remise à zéro entre-temps (autre catégorie, rafraîchissement),
/// le résultat arrivé en retard est **ignoré** (`PagedList.finishLoad` renvoie `nil`).
struct PageTicket: Equatable, Sendable {
    let offset: Int
    let generation: Int
}

/// Logique **pure** (aucune I/O, aucun SwiftUI) de la pagination incrémentale d'un catalogue :
/// fusion sans doublon dans l'ordre d'arrivée, offset SQL = lignes brutes consommées (et non
/// éléments affichés, pour que les filtres — chaînes masquées — ne décalent jamais la lecture),
/// fin de liste, anti-courses par génération. Mutée **uniquement sur le MainActor** par les
/// modèles de vue ; les lectures SQL, elles, tournent hors du main actor.
struct PagedList<Item: Identifiable> {
    private(set) var pageSize: Int
    /// Nombre d'éléments en queue de liste dont l'apparition déclenche la page suivante
    /// (préchargement : la page arrive avant que l'utilisateur touche le fond).
    let prefetchDistance: Int

    private(set) var items: [Item] = []
    /// Offset SQL de la prochaine page = nombre de lignes brutes déjà lues.
    private(set) var nextOffset = 0
    private(set) var hasMore = true
    private(set) var isLoading = false
    private(set) var generation = 0
    private var seen = Set<Item.ID>()

    init(pageSize: Int = 100, prefetchDistance: Int = 24) {
        precondition(pageSize > 0)
        self.pageSize = pageSize
        self.prefetchDistance = max(1, prefetchDistance)
    }

    /// Repart de zéro (changement de catégorie / rafraîchissement). Invalide toute lecture en vol.
    /// `pageSize` optionnel : la taille de page peut dépendre de la source (Xtream / M3U). La
    /// génération ne repart JAMAIS de zéro (une lecture en vol d'avant ne doit pas être confondue
    /// avec une lecture de la nouvelle liste).
    mutating func reset(pageSize newSize: Int? = nil) {
        if let newSize, newSize > 0 { pageSize = newSize }
        items = []
        seen = []
        nextOffset = 0
        hasMore = true
        isLoading = false
        generation += 1
    }

    /// Liste **complète d'un coup** (catégories synthétiques Favoris / Revoir, résolution par ids) :
    /// pas de page suivante.
    mutating func replaceAll(_ newItems: [Item]) {
        reset()
        _ = appendUnique(newItems)
        nextOffset = items.count
        hasMore = false
    }

    /// Retire des éléments déjà affichés (chaîne masquée) **sans** toucher à l'offset ni à l'ensemble
    /// des ids vus : la lecture SQL de la page suivante reste alignée sur les lignes brutes.
    mutating func removeAll(where shouldRemove: (Item) -> Bool) {
        items.removeAll(where: shouldRemove)
    }

    /// Démarre une lecture de page. `nil` si une lecture est déjà en vol ou si la liste est finie.
    mutating func beginLoad() -> PageTicket? {
        guard hasMore, !isLoading else { return nil }
        isLoading = true
        return PageTicket(offset: nextOffset, generation: generation)
    }

    /// Fusionne la page lue. `page` = lignes **brutes** (avant filtre) ; `include` filtre l'affichage.
    /// Renvoie le nombre d'éléments réellement ajoutés, ou `nil` si le billet est périmé.
    @discardableResult
    mutating func finishLoad(_ ticket: PageTicket, page: [Item],
                             include: (Item) -> Bool = { _ in true }) -> Int? {
        guard ticket.generation == generation else { return nil }
        isLoading = false
        nextOffset = ticket.offset + page.count
        hasMore = page.count >= pageSize          // page courte = fin du catalogue
        return appendUnique(page.filter(include))
    }

    /// Échec de lecture : la liste reste telle quelle, `hasMore` inchangé (un « Réessayer » relit
    /// la même page). Sans effet si le billet est périmé.
    mutating func failLoad(_ ticket: PageTicket) {
        guard ticket.generation == generation else { return }
        isLoading = false
    }

    /// `true` si `id` fait partie des derniers éléments (zone de préchargement) et qu'il reste
    /// des pages. Compare sur un suffixe borné : fiable en multi-colonnes (le tout dernier item
    /// n'est pas forcément le seul à apparaître) et en O(`prefetchDistance`).
    func shouldLoadMore(whenAppearing id: Item.ID) -> Bool {
        guard hasMore, !isLoading, !items.isEmpty else { return false }
        return items.suffix(prefetchDistance).contains { $0.id == id }
    }

    private mutating func appendUnique(_ newItems: [Item]) -> Int {
        var added = 0
        for item in newItems where seen.insert(item.id).inserted {
            items.append(item)
            added += 1
        }
        return added
    }
}

/// Libellé FR du compteur « n résultats » affiché au-dessus des grilles paginées (pur → testable).
enum ResultCountLabel {
    static func text(_ count: Int) -> String {
        switch count {
        case ..<1: return String(localized: "Aucun résultat")
        case 1:    return String(localized: "1 résultat")
        default:   return String(localized: "\(count.formatted()) résultats")
        }
    }
}
