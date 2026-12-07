import SwiftUI

/// Accès dont l'écran « Titres d'un acteur » a besoin. `PlexProvider` s'y conforme ; les tests injectent
/// une source factice. Aucune URL produite ici ne doit être journalisée ni persistée (jeton en query).
protocol PlexActorSource: Sendable {
    func libraries() async throws -> [PlexLibrary]
    func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async throws -> [PlexItem]
    func imageURL(path: String, width: Int, height: Int) -> URL
}

extension PlexProvider: PlexActorSource {}

/// Titres d'un acteur présents sur le serveur (Films + Séries), agrégés sur toutes les bibliothèques.
@MainActor
final class PlexActorTitlesViewModel: ObservableObject {
    @Published private(set) var titles: [PlexItem] = []
    @Published private(set) var phase: PlexLoadPhase = .loading

    let person: PlexPerson
    /// `nil` = aucun serveur actif / Plex pas câblé (Task 16) → état « aucun serveur ».
    private let source: PlexActorSource?

    init(person: PlexPerson, source: PlexActorSource?) {
        self.person = person
        self.source = source
        if source == nil { phase = .noServer }
    }

    func load() async {
        if phase == .loaded || phase == .empty { return }
        await reload()
    }

    func reload() async {
        guard let source else {
            titles = []
            phase = .noServer
            return
        }
        if titles.isEmpty { phase = .loading }
        do {
            let libraries = try await source.libraries().filter { $0.type == .movie || $0.type == .show }
            let found = try await source.actorTitles(person, across: libraries)
            // Défense en profondeur (contenu serveur = hostile) : on dédoublonne et on écarte les
            // types hors périmètre même si la source l'a déjà fait.
            var seen = Set<String>()
            titles = found.filter {
                ($0.type == .movie || $0.type == .show) && seen.insert($0.ratingKey).inserted
            }
            phase = titles.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            titles = []
            phase = .tokenExpired
        } catch let error as PlexError {
            titles = []
            phase = .error(error.frenchMessage)
        } catch {
            titles = []
            phase = .error(String(localized: "Impossible de charger les titres de cet acteur."))
        }
    }

    func imageURL(for path: String?, width: Int, height: Int) -> URL? {
        guard let path, !path.isEmpty, let source else { return nil }
        return source.imageURL(path: path, width: width, height: height)
    }
}

/// Grille des titres d'un acteur ; depuis cette liste on rouvre une fiche film ou série.
struct PlexActorTitlesView: View {
    @StateObject private var vm: PlexActorTitlesViewModel
    private let source: PlexMovieSource?
    private let store: PlexCredentialStore?
    private let server: PlexServer?

    init(person: PlexPerson, source: PlexMovieSource? = nil,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.source = source
        self.store = store
        self.server = server
        _vm = StateObject(wrappedValue: PlexActorTitlesViewModel(person: person, source: source))
    }

    var body: some View {
        content
            .background(Theme.background)
            .navigationTitle(Text(verbatim: vm.person.tag))   // texte serveur : jamais interprété
            .navigationBarTitleDisplayMode(.inline)
            .task { await vm.load() }
    }

    @ViewBuilder
    private var content: some View {
        switch vm.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            grid
        case .empty, .noServer, .tokenExpired, .error:
            PlexStateView(phase: vm.phase, context: .actorTitles,
                          onRetry: { Task { await vm.reload() } },
                          store: store, server: server)
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: PosterGrid.columns, spacing: 12) {
                ForEach(vm.titles) { item in
                    cell(item)
                }
            }
            .padding(12)
        }
        .refreshable { await vm.reload() }
    }

    @ViewBuilder
    private func cell(_ item: PlexItem) -> some View {
        let card = PosterCard(title: item.title,
                              posterURL: vm.imageURL(for: item.thumbPath, width: 324, height: 486)?.absoluteString,
                              rating: item.rating,
                              plexUncached: true)
        switch item.type {
        case .movie:
            NavigationLink {
                PlexMovieDetailView(item: item, source: source, store: store, server: server)
            } label: { card }.buttonStyle(.plain)
        case .show:
            NavigationLink { PlexSeriesDetailView(item: item, source: source as? PlexSeriesSource, store: store, server: server) } label: { card }.buttonStyle(.plain)
        case .season, .episode:
            card
        }
    }
}
