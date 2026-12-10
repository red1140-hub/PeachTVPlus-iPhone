import SwiftUI

@MainActor
final class SeriesListViewModel: ObservableObject {
    @Published var categories: [Category] = []
    /// Liste paginée (page de 100, fusion sans doublon), mutée uniquement sur le MainActor ;
    /// lectures SQL hors du main actor (`CatalogStore.offMain`).
    @Published private(set) var paged = PagedList<Series>(pageSize: SeriesListViewModel.pageSize)
    @Published var selectedCategoryId: String? = SeriesListViewModel.allId   // défaut = « Toutes »
    @Published var isLoading = false
    @Published var syncError: String?
    @Published private(set) var totalCount: Int?
    @Published private(set) var loadFailed = false

    static let allId = "__all__"
    static let favId = "__fav__"
    nonisolated static let pageSize = 100

    private let container: AppContainer
    private var hasLoaded = false
    private var syncStamp: Date?
    init(container: AppContainer) { self.container = container }

    private var playlistId: String? { container.repository.activePlaylist?.id }

    var series: [Series] { paged.items }
    var hasMore: Bool { paged.hasMore }
    var showsInitialSpinner: Bool { (isLoading || paged.isLoading) && paged.items.isEmpty }

    private func readCategories() async -> [Category] {
        (try? await container.catalogStore.offMain { try $0.categories(type: .series) }) ?? []
    }

    func loadInitial() async {
        guard !hasLoaded else { return }
        isLoading = true
        defer { isLoading = false }
        var cats = await readCategories()
        if cats.isEmpty, !container.isM3uActive {
            await container.catalogSync.sync()          // décodage + écriture hors main actor
            syncError = container.catalogSync.lastError
            cats = await readCategories()
        }
        syncStamp = container.catalogSync.lastSyncedAt
        categories = cats
        reload()
        if !cats.isEmpty { hasLoaded = true }
    }

    func refresh() async {
        guard !container.isM3uActive else { return }   // M3U : aucune synchro depuis Films/Séries
        isLoading = true
        defer { isLoading = false }
        await container.catalogSync.sync()
        syncError = container.catalogSync.lastError
        syncStamp = container.catalogSync.lastSyncedAt
        categories = await readCategories()
        reload()
    }

    func select(_ id: String?) { selectedCategoryId = id; reload() }

    /// Au retour : pas de remise à zéro d'une catégorie normale (on garde défilement et pages) ;
    /// relecture seulement après une synchro faite ailleurs, ou pour « Favoris ».
    func reloadState() {
        guard hasLoaded else { return }
        let stamp = container.catalogSync.lastSyncedAt
        if stamp != syncStamp {
            syncStamp = stamp
            Task { [self] in
                categories = await readCategories()
                reload()
            }
        } else if selectedCategoryId == Self.favId {
            loadFavorites(ticket: nil)
        }
    }

    // MARK: Pagination

    func loadMoreIfNeeded(current show: Series) {
        guard paged.shouldLoadMore(whenAppearing: show.id) else { return }
        loadNextPage()
    }

    func loadNextPageIfPossible() { loadNextPage() }

    private func reload() {
        paged.reset()                 // invalide toute lecture en vol (génération)
        totalCount = nil
        loadFailed = false
        if selectedCategoryId == Self.favId {
            if let ticket = paged.beginLoad() { loadFavorites(ticket: ticket) }
        } else {
            loadNextPage()
        }
    }

    private func loadNextPage() {
        if selectedCategoryId == Self.favId { return }
        guard let ticket = paged.beginLoad() else { return }
        loadFailed = false
        let store = container.catalogStore
        let category: String? = (selectedCategoryId == Self.allId) ? nil : selectedCategoryId
        let size = paged.pageSize
        Task { [self] in
            do {
                let offset = ticket.offset
                let result = try await store.offMain { store -> SeriesPageResult in
                    let page = try store.series(categoryId: category, limit: size, offset: offset)
                    var total: Int?
                    if offset == 0 { total = try store.seriesCount(categoryId: category) }
                    return SeriesPageResult(series: page, total: total)
                }
                guard let added = paged.finishLoad(ticket, page: result.series) else { return }   // périmé
                if let total = result.total { totalCount = total }
                if added == 0, paged.hasMore { loadNextPage() }   // page 100 % doublons : on enchaîne
            } catch {
                paged.failLoad(ticket)
                if ticket.generation == paged.generation { loadFailed = true }
                RedactingLogger.error("Lecture du catalogue (séries) échouée — \(error)")
            }
        }
    }

    /// Séries cochées **Favoris** (liste complète, lue hors main). `ticket == nil` = rafraîchissement discret.
    private func loadFavorites(ticket: PageTicket?) {
        let store = container.catalogStore
        let pid = playlistId
        let generation = paged.generation
        Task { [self] in
            do {
                let items = try await store.offMain { store -> [Series] in
                    guard let pid else { return [] }
                    return try store.favorites(playlistId: pid, contentType: .series).map {
                        Series(id: $0.itemId, name: $0.name ?? $0.itemId, posterURL: $0.posterURL,
                               categoryId: nil, rating: nil)
                    }
                }
                guard generation == paged.generation else { return }
                paged.replaceAll(items)
                totalCount = items.count
            } catch {
                if let ticket { paged.failLoad(ticket) }
                if generation == paged.generation { loadFailed = ticket != nil }
                RedactingLogger.error("Lecture des séries favorites échouée — \(error)")
            }
        }
    }

    /// Menu : « Favoris » (#1), « Toutes », puis les catégories réelles.
    var menuCategories: [Category] {
        var out: [Category] = [
            Category(id: Self.favId, name: "★ Favoris", contentType: .series),
            Category(id: Self.allId, name: "Toutes", contentType: .series)
        ]
        out.append(contentsOf: categories)
        return out
    }

    var selectedCategoryName: String {
        switch selectedCategoryId {
        case Self.favId:      return "★ Favoris"
        case nil, Self.allId: return "Toutes"
        default:              return categories.first { $0.id == selectedCategoryId }?.name ?? String(localized: "Catégorie")
        }
    }
}

/// Page de séries lue hors main actor (+ total de la catégorie à la 1re page).
private struct SeriesPageResult: Sendable {
    let series: [Series]
    let total: Int?
}

/// Écran **Séries** : grille adaptative de pochettes, filtre par catégorie (défaut « À l'affiche »),
/// tap → `SeriesDetailView` (saisons/épisodes, déjà existant). Sous-onglet de l'Accueil.
struct SeriesListView: View {
    @StateObject private var vm: SeriesListViewModel
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        _vm = StateObject(wrappedValue: SeriesListViewModel(container: container))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !vm.categories.isEmpty {
                    CategoryDropdown(selectedName: vm.selectedCategoryName,
                                     entries: vm.menuCategories,
                                     selectedId: vm.selectedCategoryId,
                                     onSelect: { vm.select($0) })
                    Divider()
                }
                content
            }
            .toolbar(.hidden, for: .navigationBar)
            .task { await vm.loadInitial() }
            .onAppear { vm.reloadState() }
        }
    }

    @ViewBuilder private var content: some View {
        if container.isM3uActive {
            // Liste M3U : Direct seulement, aucune requête réseau d'ici (état vide explicite).
            ContentUnavailableView("Direct seulement",
                                   systemImage: "tv",
                                   description: Text("Cette liste M3U ne contient que des chaînes Direct."))
        } else if vm.showsInitialSpinner {
            ProgressView("Chargement du catalogue…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.series.isEmpty {
            emptyState
        } else {
            grid
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let total = vm.totalCount {
                    Text(ResultCountLabel.text(total))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.top, 6)
                }
                LazyVGrid(columns: PosterGrid.columns, spacing: 14) {
                    ForEach(vm.series) { show in
                        NavigationLink {
                            SeriesDetailView(series: show, container: container)
                        } label: {
                            PosterCard(title: show.name, posterURL: show.posterURL, rating: show.rating)
                        }
                        .buttonStyle(.plain)
                        .onAppear { vm.loadMoreIfNeeded(current: show) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                pagingFooter
            }
        }
        .refreshable { await vm.refresh() }
    }

    /// Pied de grille : spinner « page suivante » (filet de sécurité du déclenchement par item) ou,
    /// après un échec, message + « Réessayer ».
    @ViewBuilder private var pagingFooter: some View {
        if vm.loadFailed {
            VStack(spacing: 8) {
                Text("Chargement de la suite impossible.").font(.footnote).foregroundStyle(.secondary)
                Button("Réessayer") { vm.loadNextPageIfPossible() }
            }
            .frame(maxWidth: .infinity).padding()
        } else if vm.hasMore {
            ProgressView()
                .frame(maxWidth: .infinity).padding()
                .accessibilityLabel("Chargement de la suite")
                .onAppear { vm.loadNextPageIfPossible() }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if vm.loadFailed {
            ContentUnavailableView {
                Label("Lecture du catalogue impossible", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Le catalogue local n'a pas pu être lu.")
            } actions: {
                Button("Réessayer") { vm.loadNextPageIfPossible() }
            }
        } else if let error = vm.syncError {
            ContentUnavailableView {
                Label("Catalogue indisponible", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Réessayer") { Task { await vm.refresh() } }
            }
        } else {
            ContentUnavailableView("Aucune série",
                                   systemImage: "tv",
                                   description: Text("Tirez pour rafraîchir le catalogue."))
        }
    }

}
