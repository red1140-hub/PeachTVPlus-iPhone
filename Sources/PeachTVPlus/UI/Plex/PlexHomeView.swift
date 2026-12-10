import SwiftUI

/// Accès minimal dont l'accueil Plex a besoin. `PlexProvider` s'y conforme ; les tests injectent
/// une source factice. Aucune URL produite ici ne doit être journalisée ni persistée (jeton en query).
protocol PlexHomeSource: Sendable {
    func homeHubs() async throws -> [PlexHub]
    func imageURL(path: String, width: Int, height: Int) -> URL
}

extension PlexProvider: PlexHomeSource {}

/// États de chargement de l'accueil Plex. `tokenExpired` est **distinct** de `error` (Review Focus #3) :
/// l'UI propose alors l'action « Corriger » (bandeau), jamais un écran muet.
enum PlexLoadPhase: Equatable {
    case loading
    case loaded
    case empty
    case noServer
    case tokenExpired
    case error(String)
}

@MainActor
final class PlexHomeViewModel: ObservableObject {
    @Published private(set) var hubs: [PlexHub] = []
    @Published private(set) var phase: PlexLoadPhase = .loading

    /// `nil` = aucun serveur Plex actif (état `.noServer`).
    private var source: PlexHomeSource?
    private var generation = 0          // invalide les réponses périmées (changement de serveur actif)
    /// Échec de transport (serveur injoignable à l'adresse courante) : la vue relance une résolution de
    /// connexion. Le modèle d'accès limite à un repli par fenêtre (pas de boucle).
    var onTransportFailure: (() -> Void)?

    init(source: PlexHomeSource?) {
        self.source = source
        if source == nil { phase = .noServer }
    }

    /// Le serveur actif a changé (bascule, retrait, reconnexion) : repart de zéro avec la nouvelle
    /// source (`nil` ⇒ `.noServer`). L'appelant enchaîne avec `load()`.
    func replaceSource(_ newSource: PlexHomeSource?) {
        generation += 1
        source = newSource
        hubs = []
        phase = newSource == nil ? .noServer : .loading
    }

    /// Charge une première fois ; les appels suivants ne refont rien si déjà chargé.
    func load() async {
        if phase == .loaded { return }
        await fetch()
    }

    /// Recharge à la demande (tirer pour rafraîchir, après correction du jeton…).
    func reload() async {
        await fetch()
    }

    func imageURL(for path: String?, width: Int, height: Int) -> URL? {
        guard let path, !path.isEmpty, let source else { return nil }
        return source.imageURL(path: path, width: width, height: height)
    }

    private func fetch() async {
        guard let source else {
            hubs = []
            phase = .noServer
            return
        }
        generation += 1
        let gen = generation
        if hubs.isEmpty { phase = .loading }
        do {
            // Ordre serveur conservé ; les hubs sans élément ne produisent pas de rangée fantôme.
            let result = try await source.homeHubs().filter { !$0.items.isEmpty }
            guard gen == generation else { return }     // serveur changé entre-temps : résultat périmé
            hubs = result
            phase = result.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            guard gen == generation else { return }
            hubs = []
            phase = .tokenExpired
        } catch let error as PlexError {
            guard gen == generation else { return }
            hubs = []
            phase = .error(error.frenchMessage)
            if case .transport = error { onTransportFailure?() }     // repli de connexion (un seul, côté modèle)
        } catch {
            guard gen == generation else { return }
            hubs = []
            phase = .error(String(localized: "Impossible de charger l'accueil Plex."))
        }
    }
}

/// Accueil Plex : hubs du serveur en rangées horizontales (`.hero` = larges, `.poster` = affiches).
/// Tailles pilotées par la classe de taille (iPhone compact vs iPad / paysage regular).
struct PlexHomeView: View {
    @StateObject private var vm: PlexHomeViewModel
    /// Plex actif (serveur + provider réel), recalculé quand `plexActiveServerDidChange` est posté.
    @ObservedObject private var plexAccess: PlexActiveAccessModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    private let container: AppContainer

    /// Par défaut la source est celle du serveur Plex actif de `AppContainer` (`nil` ⇒ « aucun
    /// serveur »). `source` ne sert qu'à injecter une doublure (previews / tests).
    init(container: AppContainer, source: PlexHomeSource? = nil) {
        self.container = container
        _plexAccess = ObservedObject(wrappedValue: container.plexAccess)
        _vm = StateObject(wrappedValue: PlexHomeViewModel(
            source: source ?? container.plexAccess.access?.home))
    }

    private var regular: Bool { sizeClass == .regular }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                topBar
                Divider()
                content
            }
            .background(Theme.background)
            .toolbar(.hidden, for: .navigationBar)
        }
        .task {
            let model = plexAccess
            vm.onTransportFailure = { Task { await model.resolveAfterTransportFailure() } }
            await vm.load()
        }
        // Ouverture de l'onglet Plex : résolution de connexion asynchrone, en parallèle du chargement
        // (sans effet pour un serveur manuel ; si l'adresse change, `epoch` recharge l'accueil).
        .task { await plexAccess.resolveActive() }
        // Serveur actif changé (bascule, retrait, ajout/reconnexion) : on garde la pile de navigation
        // (l'écran « Serveurs » poussé reste ouvert) et on recharge l'accueil sur la nouvelle source.
        .onChange(of: plexAccess.epoch) { _ in
            vm.replaceSource(plexAccess.access?.home)
            Task { await vm.load() }
        }
    }

    private var topBar: some View {
        HStack {
            Text("Plex")
                .font(.title3.bold())
                .foregroundStyle(Theme.brandGradient)
            Spacer()
            NavigationLink {
                PlexServersView(store: container.plexStore)
            } label: {
                Label("Bibliothèques", systemImage: "server.rack")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(Theme.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        switch vm.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            hubList
        case .empty, .noServer, .tokenExpired, .error:
            PlexStateView(phase: vm.phase, context: .home,
                          onRetry: { Task { await vm.reload() } },
                          store: container.plexStore, server: plexAccess.access?.server,
                          allowServersFallback: true)
        }
    }

    private var hubList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(vm.hubs) { hub in
                    hubRow(hub)
                }
            }
            .padding(.vertical, 12)
        }
        .refreshable { await vm.reload() }
    }

    private func hubRow(_ hub: PlexHub) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(hub.title)               // texte serveur : affiché tel quel, jamais interprété
                .font(.headline)
                .padding(.horizontal, 12)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(hub.items) { item in
                        card(item, hub: hub)
                    }
                }
                .padding(.horizontal, 12)
            }
        }
    }

    /// Vignette cliquable : film → fiche film, série → fiche série (source = serveur actif).
    /// Saisons/épisodes (« Continuer à regarder ») : vignette non navigable, comme en bibliothèque.
    @ViewBuilder
    private func card(_ item: PlexItem, hub: PlexHub) -> some View {
        let view = PlexItemCard(item: item, style: hub.style, regular: regular,
                                imageURL: vm.imageURL(for: cardPath(item, hub.style),
                                                      width: cardWidth(hub.style) * 3,
                                                      height: cardHeight(hub.style) * 3))
        let access = plexAccess.access
        switch item.type {
        case .movie where access != nil:
            NavigationLink {
                PlexMovieDetailView(item: item, source: access?.provider,
                                    store: container.plexStore, server: access?.server)
            } label: { view }.buttonStyle(.plain)
        case .show where access != nil:
            NavigationLink {
                PlexSeriesDetailView(item: item, source: access?.series,
                                     store: container.plexStore, server: access?.server)
            } label: { view }.buttonStyle(.plain)
        default:
            view
        }
    }

    private func cardPath(_ item: PlexItem, _ style: PlexHubStyle) -> String? {
        style == .hero ? (item.artPath ?? item.thumbPath) : item.thumbPath
    }

    private func cardWidth(_ style: PlexHubStyle) -> Int {
        PlexItemCard.size(style: style, regular: regular).width
    }

    private func cardHeight(_ style: PlexHubStyle) -> Int {
        PlexItemCard.size(style: style, regular: regular).height
    }
}

/// Vignette d'un hub : `.hero` = bandeau 16:9, `.poster` = affiche 2:3 (+ barre de reprise si vue partielle).
struct PlexItemCard: View {
    let item: PlexItem
    let style: PlexHubStyle
    let regular: Bool
    let imageURL: URL?

    static func size(style: PlexHubStyle, regular: Bool) -> (width: Int, height: Int) {
        switch style {
        case .hero:   return regular ? (400, 225) : (280, 158)
        case .poster: return regular ? (160, 240) : (120, 180)
        }
    }

    var body: some View {
        let size = Self.size(style: style, regular: regular)
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.12))
                if let imageURL {
                    PlexAsyncImage(url: imageURL) { phase in
                        switch phase {
                        case .success(let image): image.resizable().scaledToFill()
                        case .empty:   ProgressView()
                        case .failure: placeholder
                        }
                    }
                } else {
                    placeholder
                }
                if let progress {
                    ProgressView(value: progress).tint(Theme.accent).padding(6)
                }
            }
            .frame(width: CGFloat(size.width), height: CGFloat(size.height))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(item.title)
                .font(.caption)
                .lineLimit(2)
                .frame(width: CGFloat(size.width), alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var progress: Double? {
        guard let offset = item.viewOffsetMs, let duration = item.durationMs,
              duration > 0, offset > 0 else { return nil }
        return min(1, Double(offset) / Double(duration))
    }

    private var placeholder: some View {
        Image(systemName: "film").font(.title).foregroundStyle(Theme.accent)
    }
}
