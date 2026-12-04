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

    /// `nil` = aucun serveur Plex configuré (câblage `AppContainer` : Task 16).
    private let source: PlexHomeSource?

    init(source: PlexHomeSource?) {
        self.source = source
        if source == nil { phase = .noServer }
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
        if hubs.isEmpty { phase = .loading }
        do {
            // Ordre serveur conservé ; les hubs sans élément ne produisent pas de rangée fantôme.
            let result = try await source.homeHubs().filter { !$0.items.isEmpty }
            hubs = result
            phase = result.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            hubs = []
            phase = .tokenExpired
        } catch let error as PlexError {
            hubs = []
            phase = .error(error.frenchMessage)
        } catch {
            hubs = []
            phase = .error(String(localized: "Impossible de charger l'accueil Plex."))
        }
    }
}

/// Accueil Plex : hubs du serveur en rangées horizontales (`.hero` = larges, `.poster` = affiches).
/// Tailles pilotées par la classe de taille (iPhone compact vs iPad / paysage regular).
struct PlexHomeView: View {
    @StateObject private var vm: PlexHomeViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    private let container: AppContainer

    /// `source` = `nil` tant que `AppContainer` n'expose pas de `PlexProvider` (Task 16).
    init(container: AppContainer, source: PlexHomeSource? = nil) {
        self.container = container
        _vm = StateObject(wrappedValue: PlexHomeViewModel(source: source))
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
        .task { await vm.load() }
    }

    private var topBar: some View {
        HStack {
            Text("Plex")
                .font(.title3.bold())
                .foregroundStyle(Theme.brandGradient)
            Spacer()
            NavigationLink {
                PlexServersView()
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
        case .empty:
            message(icon: "tray", title: String(localized: "Rien à afficher"),
                    detail: String(localized: "Le serveur Plex n'a renvoyé aucune rangée pour l'instant."),
                    action: (String(localized: "Réessayer"), { Task { await vm.reload() } }))
        case .noServer:
            message(icon: "server.rack", title: String(localized: "Aucun serveur Plex"),
                    detail: String(localized: "Ajoute un serveur Plex pour parcourir ta bibliothèque."),
                    link: String(localized: "Ajouter un serveur"))
        case .tokenExpired:
            message(icon: "key.slash", title: String(localized: "Jeton Plex expiré"),
                    detail: String(localized: "Le jeton Plex est expiré ou invalide."),
                    link: String(localized: "Corriger"))
        case .error(let text):
            message(icon: "exclamationmark.triangle", title: String(localized: "Erreur Plex"),
                    detail: text,
                    action: (String(localized: "Réessayer"), { Task { await vm.reload() } }))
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
                        PlexItemCard(item: item, style: hub.style, regular: regular,
                                     imageURL: vm.imageURL(for: cardPath(item, hub.style),
                                                           width: cardWidth(hub.style) * 3,
                                                           height: cardHeight(hub.style) * 3))
                    }
                }
                .padding(.horizontal, 12)
            }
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

    @ViewBuilder
    private func message(icon: String, title: String, detail: String,
                         action: (String, () -> Void)? = nil, link: String? = nil) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(Theme.accent)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let action {
                Button(action.0, action: action.1).buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            if let link {
                NavigationLink(link) { PlexServersView() }
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    AsyncImage(url: imageURL) { phase in
                        switch phase {
                        case .success(let image): image.resizable().scaledToFill()
                        case .empty:   ProgressView()
                        default:       placeholder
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
