import SwiftUI

@MainActor
final class FavoritesViewModel: ObservableObject {
    @Published private(set) var liveFavorites: [FavoriteRecord] = []
    @Published private(set) var movieFavorites: [FavoriteRecord] = []
    @Published private(set) var seriesFavorites: [FavoriteRecord] = []
    @Published var reorderFailed = false

    private let container: AppContainer
    init(container: AppContainer) { self.container = container }

    func reload() {
        guard let pid = container.repository.activePlaylist?.id else {
            liveFavorites = []; movieFavorites = []; seriesFavorites = []
            return
        }
        liveFavorites = (try? container.catalogStore.favorites(playlistId: pid, contentType: .live)) ?? []
        movieFavorites = (try? container.catalogStore.favorites(playlistId: pid, contentType: .vod)) ?? []
        seriesFavorites = (try? container.catalogStore.favorites(playlistId: pid, contentType: .series)) ?? []
    }

    func remove(contentType: ContentType, itemId: String) {
        guard let pid = container.repository.activePlaylist?.id else { return }
        try? container.catalogStore.removeFavorite(playlistId: pid, contentType: contentType, itemId: itemId)
        reload()
    }

    /// Glisser-déposer de la section Direct : persiste l'ordre dense 1..n (même API que le menu Monter/Descendre).
    func moveLive(from source: IndexSet, to destination: Int) {
        guard let pid = container.repository.activePlaylist?.id else { return }
        var ids = liveFavorites.map(\.itemId)
        ids.move(fromOffsets: source, toOffset: destination)
        do {
            try container.catalogStore.reorderFavorites(playlistId: pid, contentType: .live, orderedItemIds: ids)
        } catch {
            reorderFailed = true
        }
        reload()
    }

    /// Résolution async via le point d'entrée unique (Xtream ou table d'URLs M3U).
    func liveRequest(_ record: FavoriteRecord) async -> PlaybackRequest? {
        await container.liveRequest(id: record.itemId, name: record.name ?? record.itemId)
    }

    func movieRequest(_ record: FavoriteRecord) -> PlaybackRequest? {
        container.activeFactory.map {
            PlaybackRequest(url: $0.movieURL(id: record.itemId, ext: PlaybackURLBuilder.defaultVodExtension),
                            title: record.name ?? record.itemId, isLive: false)
        }
    }

    var isEmpty: Bool { liveFavorites.isEmpty && movieFavorites.isEmpty && seriesFavorites.isEmpty }
}

struct FavoritesView: View {
    @StateObject private var vm: FavoritesViewModel
    @State private var presentation: PlayerPresentation?
    @State private var playbackError = false
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        _vm = StateObject(wrappedValue: FavoritesViewModel(container: container))
    }

    var body: some View {
        NavigationStack {
            Group {
                if vm.isEmpty {
                    ContentUnavailableView("Aucun favori",
                                           systemImage: "star",
                                           description: Text("Ajoutez des chaînes et des films à vos favoris pour les retrouver ici."))
                } else {
                    list
                }
            }
            .navigationTitle("Favoris")
            .onAppear { vm.reload() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // Réordre des chaînes (≥ 2 favoris Direct) ; Films/Séries restent non réordonnables.
                    if vm.liveFavorites.count >= 2 { EditButton() }
                }
            }
            .alert("Réorganisation impossible", isPresented: $vm.reorderFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("L'ordre des favoris n'a pas pu être enregistré. Réessayez.")
            }
            .alert("Lecture impossible", isPresented: $playbackError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Cette chaîne n'est plus dans la playlist ou la playlist est injoignable.")
            }
            .fullScreenCover(item: $presentation) { p in
                PlayerView(request: p.request, onClose: { presentation = nil })
            }
        }
    }

    /// Série minimale reconstituée depuis un favori (seul `id` est requis pour charger le détail).
    private static func series(from fav: FavoriteRecord) -> Series {
        Series(id: fav.itemId, name: fav.name ?? fav.itemId,
               posterURL: fav.posterURL, categoryId: nil, rating: nil)
    }

    private var list: some View {
        List {
            if !vm.liveFavorites.isEmpty {
                Section("Direct") {
                    ForEach(vm.liveFavorites, id: \.itemId) { fav in
                        Button(fav.name ?? fav.itemId) {
                            Task {
                                if let r = await vm.liveRequest(fav) {
                                    presentation = PlayerPresentation(request: r)
                                } else {
                                    playbackError = true
                                }
                            }
                        }
                        .swipeActions {
                            Button("Retirer", role: .destructive) {
                                vm.remove(contentType: .live, itemId: fav.itemId)
                            }
                        }
                    }
                    .onMove { source, destination in vm.moveLive(from: source, to: destination) }
                }
            }
            if !vm.movieFavorites.isEmpty {
                Section("Films") {
                    ForEach(vm.movieFavorites, id: \.itemId) { fav in
                        Button(fav.name ?? fav.itemId) {
                            if let r = vm.movieRequest(fav) { presentation = PlayerPresentation(request: r) }
                        }
                        .swipeActions {
                            Button("Retirer", role: .destructive) {
                                vm.remove(contentType: .vod, itemId: fav.itemId)
                            }
                        }
                    }
                }
            }
            if !vm.seriesFavorites.isEmpty {
                Section("Séries") {
                    ForEach(vm.seriesFavorites, id: \.itemId) { fav in
                        NavigationLink {
                            SeriesDetailView(series: Self.series(from: fav), container: container)
                        } label: {
                            Text(fav.name ?? fav.itemId)
                        }
                        .swipeActions {
                            Button("Retirer", role: .destructive) {
                                vm.remove(contentType: .series, itemId: fav.itemId)
                            }
                        }
                    }
                }
            }
        }
    }
}
