import SwiftUI

/// Une page de bibliothèque. `rawCount` = éléments bruts renvoyés par le serveur (avant filtrage du
/// mapping) : `rawCount >= taille de page` ⇒ il peut rester des pages.
struct PlexItemPage: Equatable, Sendable {
    let items: [PlexItem]
    let rawCount: Int
}

/// Accès minimal dont le parcours de bibliothèque a besoin. `PlexProvider` s'y conforme ; les tests
/// injectent une source factice. Aucune URL produite ici ne doit être journalisée ni persistée.
protocol PlexLibrarySource: Sendable {
    func libraryPage(_ library: PlexLibrary, sort: PlexSort?, unwatchedOnly: Bool,
                     offset: Int, limit: Int) async throws -> PlexItemPage
    func imageURL(path: String, width: Int, height: Int) -> URL
}

extension PlexProvider: PlexLibrarySource {}

/// Fabrique la source d'un serveur donné (point de câblage temporaire jusqu'à `AppContainer`, Task 16).
enum PlexLibrarySourceFactory {
    static func make(server: PlexServer, token: String) -> PlexLibrarySource {
        let builder = PlexURLBuilder(server: server, token: token)
        let api = PlexAPI(builder: builder, token: token, clientId: PlexClientIdentifier.current)
        return PlexProvider(api: api, builder: builder, token: token)
    }
}

@MainActor
final class PlexLibraryViewModel: ObservableObject {
    @Published private(set) var items: [PlexItem] = []
    @Published private(set) var phase: PlexLoadPhase = .loading
    @Published private(set) var sort: PlexSort = .titleAsc
    @Published private(set) var unwatchedOnly = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var loadMoreFailed = false
    @Published private(set) var canLoadMore = false

    let library: PlexLibrary
    let pageSize: Int
    /// `nil` = aucun serveur actif / Plex pas câblé (Task 16) → état « aucun serveur ».
    private let source: PlexLibrarySource?
    private var offset = 0
    private var seen = Set<String>()
    private var generation = 0          // invalide les réponses périmées (changement de tri/filtre)

    /// Nombre d'éléments restants sous lequel on précharge la page suivante.
    private let prefetchDistance = 12

    init(library: PlexLibrary, source: PlexLibrarySource?, pageSize: Int = 60) {
        self.library = library
        self.source = source
        self.pageSize = max(1, pageSize)
        if source == nil { phase = .noServer }
    }

    /// Charge la première page une seule fois.
    func load() async {
        if phase == .loaded || phase == .empty { return }
        await reload()
    }

    /// Repart de la première page (tri/filtre changé, tirer pour rafraîchir, après reconnexion…).
    func reload() async {
        guard let source else {
            items = []
            phase = .noServer
            return
        }
        generation += 1
        let gen = generation
        offset = 0
        seen = []
        canLoadMore = false
        loadMoreFailed = false
        isLoadingMore = false
        if items.isEmpty { phase = .loading }
        do {
            let page = try await source.libraryPage(library, sort: sort, unwatchedOnly: unwatchedOnly,
                                                    offset: 0, limit: pageSize)
            guard gen == generation else { return }
            items = []
            append(page)
            phase = (items.isEmpty && !canLoadMore) ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch {
            guard gen == generation else { return }
            items = []
            phase = Self.phase(for: error, fallback: String(localized: "Impossible de charger la bibliothèque."))
        }
    }

    func changeSort(_ newSort: PlexSort) async {
        guard newSort != sort else { return }
        sort = newSort
        await reload()
    }

    func setUnwatchedOnly(_ value: Bool) async {
        guard value != unwatchedOnly else { return }
        unwatchedOnly = value
        await reload()
    }

    /// À appeler à l'apparition d'une vignette : précharge la suite si elle est proche de la fin.
    func loadMoreIfNeeded(after item: PlexItem) async {
        guard let index = items.firstIndex(where: { $0.ratingKey == item.ratingKey }),
              index >= items.count - prefetchDistance else { return }
        await loadMore()
    }

    func loadMore() async {
        guard let source, canLoadMore, !isLoadingMore, phase == .loaded else { return }
        let gen = generation
        isLoadingMore = true
        loadMoreFailed = false
        do {
            let page = try await source.libraryPage(library, sort: sort, unwatchedOnly: unwatchedOnly,
                                                    offset: offset, limit: pageSize)
            guard gen == generation else { return }
            append(page)
            isLoadingMore = false
            if items.isEmpty && !canLoadMore { phase = .empty }
        } catch is CancellationError {
            if gen == generation { isLoadingMore = false }
        } catch PlexError.tokenExpired {
            guard gen == generation else { return }
            isLoadingMore = false
            phase = .tokenExpired
        } catch {
            guard gen == generation else { return }
            isLoadingMore = false
            loadMoreFailed = true        // la grille reste affichée ; bouton « Réessayer » en pied
        }
    }

    func imageURL(for path: String?, width: Int, height: Int) -> URL? {
        guard let path, !path.isEmpty, let source else { return nil }
        return source.imageURL(path: path, width: width, height: height)
    }

    // MARK: - Interne

    /// Ajoute la page sans doublon (une insertion serveur entre deux pages décale les éléments).
    /// Le décalage avance du nombre **brut** d'éléments reçus.
    private func append(_ page: PlexItemPage) {
        offset += page.rawCount
        var insertedAny = false
        for item in page.items where seen.insert(item.ratingKey).inserted {
            items.append(item)
            insertedAny = true
        }
        // Garde-fou : un serveur qui ignore X-Plex-Container-Size renverrait la même page
        // en boucle (rawCount >= pageSize indéfiniment → requêtes infinies). On ne continue
        // que si la page a réellement apporté de nouveaux éléments (contenu serveur = hostile).
        canLoadMore = page.rawCount >= pageSize && insertedAny
    }

    private static func phase(for error: Error, fallback: String) -> PlexLoadPhase {
        if let plex = error as? PlexError {
            return plex == .tokenExpired ? .tokenExpired : .error(plex.frenchMessage)
        }
        return .error(fallback)
    }
}

/// Parcours d'une bibliothèque Plex : grille d'affiches adaptative (même grille que Films/Séries Xtream),
/// tri, filtre « non vus », chargement par pages.
struct PlexLibraryView: View {
    @StateObject private var vm: PlexLibraryViewModel
    private let store: PlexCredentialStore?
    private let server: PlexServer?
    private let source: PlexLibrarySource?

    /// `source` = `nil` tant qu'aucun serveur actif n'est fourni (Task 16 : `AppContainer`).
    /// `PlexServersView` passe la source du serveur actif ; `store`/`server` servent à « Reconnecter ».
    init(library: PlexLibrary, source: PlexLibrarySource? = nil,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.store = store
        self.server = server
        self.source = source
        _vm = StateObject(wrappedValue: PlexLibraryViewModel(library: library, source: source))
    }

    var body: some View {
        content
            .background(Theme.background)
            .navigationTitle(Text(verbatim: vm.library.title))   // texte serveur : jamais interprété
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .task { await vm.load() }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker(selection: Binding(get: { vm.sort },
                                          set: { new in Task { await vm.changeSort(new) } })) {
                    Text("Titre (A-Z)").tag(PlexSort.titleAsc)
                    Text("Année").tag(PlexSort.year)
                    Text("Ajout récent").tag(PlexSort.addedAt)
                } label: {
                    Text("Trier par")
                }
                Toggle(isOn: Binding(get: { vm.unwatchedOnly },
                                     set: { new in Task { await vm.setUnwatchedOnly(new) } })) {
                    Text("Non vus seulement")
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .accessibilityLabel(Text("Trier et filtrer"))
            }
            .disabled(vm.phase == .noServer)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch vm.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            grid
        case .empty:
            message(icon: "tray", title: String(localized: "Bibliothèque vide"),
                    detail: vm.unwatchedOnly
                        ? String(localized: "Aucun titre non vu dans cette bibliothèque.")
                        : String(localized: "Cette bibliothèque ne contient aucun titre."),
                    retry: vm.unwatchedOnly ? nil : { Task { await vm.reload() } })
        case .noServer:
            message(icon: "server.rack", title: String(localized: "Aucun serveur Plex actif"),
                    detail: String(localized: "Choisis un serveur Plex pour parcourir cette bibliothèque."),
                    retry: nil)
        case .tokenExpired:
            message(icon: "key.slash", title: String(localized: "Jeton Plex expiré"),
                    detail: String(localized: "Le jeton Plex est expiré ou invalide."),
                    retry: nil, reconnect: true)
        case .error(let text):
            message(icon: "exclamationmark.triangle", title: String(localized: "Erreur Plex"),
                    detail: text, retry: { Task { await vm.reload() } })
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: PosterGrid.columns, spacing: 12) {
                ForEach(vm.items) { item in
                    cell(item)
                        .onAppear { Task { await vm.loadMoreIfNeeded(after: item) } }
                }
            }
            .padding(12)
            footer
        }
        .refreshable { await vm.reload() }
    }

    @ViewBuilder
    private var footer: some View {
        if vm.loadMoreFailed {
            VStack(spacing: 8) {
                Text("Impossible de charger la suite.").font(.footnote).foregroundStyle(.secondary)
                Button("Réessayer") { Task { await vm.loadMore() } }
                    .buttonStyle(.bordered).tint(Theme.accent)
            }
            .padding(.bottom, 16)
        } else if vm.canLoadMore {
            ProgressView()
                .padding(.bottom, 16)
                .onAppear { Task { await vm.loadMore() } }
        }
    }

    @ViewBuilder
    private func cell(_ item: PlexItem) -> some View {
        let card = PosterCard(title: item.title,
                              posterURL: vm.imageURL(for: item.thumbPath, width: 324, height: 486)?.absoluteString,
                              rating: item.rating)
        switch item.type {
        case .movie:
            // `PlexProvider` (source réelle) est aussi une `PlexMovieSource` ; une doublure de test non.
            NavigationLink {
                PlexMovieDetailView(item: item, source: source as? PlexMovieSource, store: store, server: server)
            } label: { card }.buttonStyle(.plain)
        case .show:
            NavigationLink { PlexSeriesDetailView(item: item, source: source as? PlexSeriesSource, store: store, server: server) } label: { card }.buttonStyle(.plain)
        case .season, .episode:
            card      // hors périmètre d'une bibliothèque Films/Séries : non navigable
        }
    }

    @ViewBuilder
    private func message(icon: String, title: String, detail: String,
                         retry: (() -> Void)?, reconnect: Bool = false) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(Theme.accent)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let retry {
                Button("Réessayer", action: retry).buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            if reconnect, let store {
                NavigationLink("Reconnecter ce serveur") {
                    PlexConnectView(store: store, reconnecting: server)
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
