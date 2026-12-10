import SwiftUI

@MainActor
final class MoviesViewModel: ObservableObject {
    @Published var categories: [Category] = []
    /// Liste paginée (page de 100, fusion sans doublon). Mutée **uniquement** sur le MainActor ;
    /// les lectures SQL se font hors du main actor (`CatalogStore.offMain`).
    @Published private(set) var paged = PagedList<Movie>(pageSize: MoviesViewModel.pageSize)
    @Published var selectedCategoryId: String? = MoviesViewModel.allId   // défaut = « Tous »
    @Published var isLoading = false
    /// Cause réelle d'un catalogue vide (voir correctif ①), `nil` si tout va bien.
    @Published var syncError: String?
    /// Nombre total de films de la catégorie (compteur « n résultats »), `nil` tant qu'inconnu.
    @Published private(set) var totalCount: Int?
    /// La lecture d'une page a échoué (pied de grille : « Réessayer »).
    @Published private(set) var loadFailed = false

    static let allId = "__all__"
    static let favId = "__fav__"
    static let revoirId = "__revoir__"
    nonisolated static let pageSize = 100

    private let container: AppContainer
    private var hasLoaded = false
    private var syncStamp: Date?
    init(container: AppContainer) { self.container = container }

    private var playlistId: String? { container.repository.activePlaylist?.id }

    var movies: [Movie] { paged.items }
    var hasMore: Bool { paged.hasMore }
    /// Spinner plein écran : synchro en cours, ou 1re page en lecture, et rien à montrer encore.
    var showsInitialSpinner: Bool { (isLoading || paged.isLoading) && paged.items.isEmpty }

    private func readCategories() async -> [Category] {
        (try? await container.catalogStore.offMain { try $0.categories(type: .vod) }) ?? []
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

    /// Au retour sur l'écran. Une catégorie normale n'a pas changé : on **ne remet pas la liste à
    /// zéro** (sinon retour de la fiche détail = retour en haut de grille, pages perdues). On ne
    /// relit que si une synchro a eu lieu ailleurs (Réglages) ou pour Favoris / Revoir.
    func reloadState() {
        guard hasLoaded else { return }
        let stamp = container.catalogSync.lastSyncedAt
        if stamp != syncStamp {
            syncStamp = stamp
            Task { [self] in
                categories = await readCategories()
                reload()
            }
        } else if Self.isSynthetic(selectedCategoryId) {
            loadSynthetic(ticket: nil)
        }
    }

    // MARK: Pagination

    /// Un des derniers films de la liste est apparu → page suivante (si elle existe).
    func loadMoreIfNeeded(current movie: Movie) {
        guard paged.shouldLoadMore(whenAppearing: movie.id) else { return }
        loadNextPage()
    }

    /// Pied de grille visible / bouton « Réessayer ».
    func loadNextPageIfPossible() { loadNextPage() }

    private static func isSynthetic(_ id: String?) -> Bool { id == favId || id == revoirId }

    private func reload() {
        paged.reset()                 // invalide toute lecture en vol (génération)
        totalCount = nil
        loadFailed = false
        if Self.isSynthetic(selectedCategoryId) {
            if let ticket = paged.beginLoad() { loadSynthetic(ticket: ticket) }
        } else {
            loadNextPage()
        }
    }

    private func loadNextPage() {
        if Self.isSynthetic(selectedCategoryId) { return }   // liste complète d'un coup, pas de page 2
        guard let ticket = paged.beginLoad() else { return }
        loadFailed = false
        let store = container.catalogStore
        let category: String? = (selectedCategoryId == Self.allId) ? nil : selectedCategoryId
        let size = paged.pageSize
        Task { [self] in
            do {
                let offset = ticket.offset
                let result = try await store.offMain { store -> MoviePageResult in
                    let page = try store.movies(categoryId: category, limit: size, offset: offset)
                    var total: Int?
                    if offset == 0 { total = try store.movieCount(categoryId: category) }
                    return MoviePageResult(movies: page, total: total)
                }
                guard let added = paged.finishLoad(ticket, page: result.movies) else { return }   // périmé
                if let total = result.total { totalCount = total }
                // Page entièrement en doublon : rien de neuf à l'écran donc aucun `onAppear` à
                // venir → on enchaîne (borné par la fin du catalogue : la page courte arrête tout).
                if added == 0, paged.hasMore { loadNextPage() }
            } catch {
                paged.failLoad(ticket)
                if ticket.generation == paged.generation { loadFailed = true }
                RedactingLogger.error("Lecture du catalogue (films) échouée — \(error)")
            }
        }
    }

    /// Favoris / Revoir : liste complète construite hors main. `ticket == nil` = rafraîchissement
    /// discret au retour d'écran (aucune remise à zéro visible).
    private func loadSynthetic(ticket: PageTicket?) {
        let store = container.catalogStore
        let wantsFavorites = (selectedCategoryId == Self.favId)
        let pid = playlistId
        let generation = paged.generation
        Task { [self] in
            do {
                let items = try await store.offMain { store -> [Movie] in
                    if wantsFavorites { return try Self.favoriteMovies(store, playlistId: pid) }
                    return try Self.recentlyWatchedMovies(store)
                }
                guard generation == paged.generation else { return }
                paged.replaceAll(items)
                totalCount = items.count
            } catch {
                if let ticket { paged.failLoad(ticket) }
                if generation == paged.generation { loadFailed = ticket != nil }
                RedactingLogger.error("Lecture du catalogue (films, favoris/revoir) échouée — \(error)")
            }
        }
    }

    /// Films cochés **Favoris** (reconstitués depuis la table favoris, scopée à la liste active).
    nonisolated private static func favoriteMovies(_ store: CatalogStore, playlistId: String?) throws -> [Movie] {
        guard let pid = playlistId else { return [] }
        let favs = try store.favorites(playlistId: pid, contentType: .vod)
        return favs.map { Movie(id: $0.itemId, name: $0.name ?? $0.itemId, posterURL: $0.posterURL,
                                categoryId: nil, containerExtension: nil, rating: nil) }
    }

    /// Films **visionnés**, du plus récent au plus ancien (positions de lecture VOD).
    nonisolated private static func recentlyWatchedMovies(_ store: CatalogStore) throws -> [Movie] {
        try store.recentPositions(limit: 50)
            .filter { $0.contentType == ContentType.vod.rawValue }
            .map { pos in
                let id = pos.contentKey.hasPrefix("movie:") ? String(pos.contentKey.dropFirst(6)) : pos.contentKey
                return Movie(id: id, name: pos.title ?? id, posterURL: pos.posterURL,
                             categoryId: nil, containerExtension: nil, rating: nil)
            }
    }

    /// Menu : « Favoris » (#1), « Revoir » (#2), « Tous », puis les catégories réelles.
    var menuCategories: [Category] {
        var out: [Category] = [
            Category(id: Self.favId, name: "★ Favoris", contentType: .vod),
            Category(id: Self.revoirId, name: "↺ Revoir", contentType: .vod),
            Category(id: Self.allId, name: "Tous", contentType: .vod)
        ]
        out.append(contentsOf: categories)
        return out
    }

    var selectedCategoryName: String {
        switch selectedCategoryId {
        case Self.favId:        return "★ Favoris"
        case Self.revoirId:     return "↺ Revoir"
        case nil, Self.allId:   return "Tous"
        default:                return categories.first { $0.id == selectedCategoryId }?.name ?? String(localized: "Catégorie")
        }
    }
}

/// Page de films lue hors main actor (+ total de la catégorie à la 1re page).
private struct MoviePageResult: Sendable {
    let movies: [Movie]
    let total: Int?
}

/// Écran **Films** : grille adaptative de pochettes, filtre par catégorie (défaut « À l'affiche »),
/// tap → fiche détail. Lecture via `PlaybackURLBuilder.movie`. Sous-onglet de l'Accueil.
struct MoviesView: View {
    @StateObject private var vm: MoviesViewModel
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        _vm = StateObject(wrappedValue: MoviesViewModel(container: container))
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
                                   systemImage: "film",
                                   description: Text("Cette liste M3U ne contient que des chaînes Direct."))
        } else if vm.showsInitialSpinner {
            ProgressView("Chargement du catalogue…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.movies.isEmpty {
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
                    ForEach(vm.movies) { movie in
                        NavigationLink {
                            MovieDetailView(movie: movie, container: container)
                        } label: {
                            PosterCard(title: movie.name, posterURL: movie.posterURL, rating: movie.rating)
                        }
                        .buttonStyle(.plain)
                        .onAppear { vm.loadMoreIfNeeded(current: movie) }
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
            ContentUnavailableView("Aucun film",
                                   systemImage: "film",
                                   description: Text("Tirez pour rafraîchir le catalogue."))
        }
    }

}

// MARK: - Fiche détail film

@MainActor
final class MovieDetailViewModel: ObservableObject {
    @Published private(set) var detail: MovieDetail?
    @Published private(set) var isLoading = false

    let movie: Movie
    private let container: AppContainer

    init(movie: Movie, container: AppContainer) {
        self.movie = movie
        self.container = container
    }

    func load() async {
        guard detail == nil else { return }
        isLoading = true
        defer { isLoading = false }
        detail = await container.repository.movieDetail(for: movie)
    }

    func request() -> PlaybackRequest? {
        container.activeFactory.map { PlaybackURLBuilder.movie(movie, factory: $0) }
    }

    var downloadKey: String { "movie:\(movie.id)" }

    func enqueueDownload() {
        guard let pid = container.repository.activePlaylist?.id,
              let factory = container.activeFactory else { return }
        let ext = (movie.containerExtension?.isEmpty == false) ? movie.containerExtension!
                                                               : PlaybackURLBuilder.defaultVodExtension
        let masked = factory.maskedStreamURLString(kind: .movie, id: movie.id, ext: ext)
        container.downloadManager.enqueue(contentKey: downloadKey, contentType: .vod,
                                          playlistId: pid, title: movie.name, maskedURL: masked, ext: ext)
    }
}

/// Fiche d'un film : affiche, titre, genre/note/date, résumé, bouton Lecture.
/// (Le téléchargement hors-ligne sera câblé au chantier ④.)
struct MovieDetailView: View {
    @StateObject private var vm: MovieDetailViewModel
    @State private var presentation: PlayerPresentation?
    @State private var resumePosition: Double?
    private let container: AppContainer

    init(movie: Movie, container: AppContainer) {
        self.container = container
        _vm = StateObject(wrappedValue: MovieDetailViewModel(movie: movie, container: container))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    PosterThumb(posterURL: vm.detail?.movie.posterURL ?? vm.movie.posterURL)
                        .frame(width: 120, height: 180)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(vm.movie.name).font(.title3.bold())
                        if let genre = vm.detail?.genre, !genre.isEmpty {
                            Text(genre).font(.caption).foregroundStyle(.secondary)
                        }
                        if let rating = vm.detail?.movie.rating ?? vm.movie.rating, rating > 0 {
                            Label(String(format: "%.1f", rating), systemImage: "star.fill")
                                .font(.caption).foregroundStyle(Theme.ratingStar)
                        }
                        if let date = vm.detail?.releaseDate, !date.isEmpty {
                            Text(date).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }

                Button {
                    if let r = vm.request() {
                        resumePosition = savedResumePosition()
                        presentation = PlayerPresentation(request: r)
                    }
                } label: {
                    Label("Lecture", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)

                DownloadControl(container: container, contentKey: vm.downloadKey) {
                    vm.enqueueDownload()
                }
                .frame(maxWidth: .infinity)

                if let plot = vm.detail?.plot, !plot.isEmpty {
                    Text(plot).font(.callout).foregroundStyle(.secondary)
                }
                if vm.isLoading && vm.detail == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding()
        }
        .navigationTitle(vm.movie.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
        .fullScreenCover(item: $presentation) { p in
            PlayerView(request: p.request,
                       onClose: { presentation = nil },
                       resumeAt: resumePosition,
                       onProgress: { pos, dur in saveProgress(position: pos, duration: dur) })
        }
    }

    // MARK: Reprise de lecture

    private var positionKey: String { "movie:\(vm.movie.id)" }

    private func savedResumePosition() -> Double? {
        guard let rec = try? container.catalogStore.position(contentKey: positionKey) else { return nil }
        return Double(rec.positionSeconds)
    }

    private func saveProgress(position: Int, duration: Int?) {
        let rec = PlaybackPositionRecord(
            contentKey: positionKey,
            contentType: ContentType.vod.rawValue,
            positionSeconds: position,
            durationSeconds: duration,
            title: vm.movie.name,
            posterURL: vm.movie.posterURL,
            updatedAt: Date().timeIntervalSince1970)
        try? container.catalogStore.savePosition(rec)
    }
}
