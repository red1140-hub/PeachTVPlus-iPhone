import SwiftUI

// Écran « Serveurs et bibliothèques » (Task 9).
//
// Choix d'architecture (documentés) :
// - Rechargement de l'accueil : à chaque changement du serveur actif, le VM poste
//   `Notification.Name.plexActiveServerDidChange` (centre injectable). Aucune donnée sensible
//   n'y circule (ni jeton ni URL). `PlexActiveAccessModel` (AppContainer) s'y abonne, reconstruit le
//   provider du serveur actif et incrémente `epoch` ; `PlexHomeView` et la recherche rechargent.
// - Navigation : l'écran est **poussé** dans la `NavigationStack` de `PlexHomeView` (liste adaptative
//   iPhone/iPad). Aucun `NavigationSplitView` global n'existe dans l'app (Films/Séries = pile + grille
//   adaptative) : Plex suit la même convention.

extension Notification.Name {
    /// Posté (thread principal) quand le serveur Plex actif change (bascule ou retrait du serveur actif).
    static let plexActiveServerDidChange = Notification.Name("PlexActiveServerDidChange")
}

/// Accès réseau dont l'écran a besoin pour **un serveur donné** (injectable en test).
/// Aucune URL produite ici ne doit être journalisée ni persistée (jeton en query).
protocol PlexServerBackend: Sendable {
    func libraries(for server: PlexServer, token: String) async throws -> [PlexLibrary]
    func ping(server: PlexServer, token: String) async -> Bool
}

/// Implémentation réelle : `PlexAPI` + `PlexProvider` construits pour le serveur demandé.
struct LivePlexServerBackend: PlexServerBackend {
    private func makeAPI(_ server: PlexServer, _ token: String) -> (api: PlexAPI, builder: PlexURLBuilder) {
        let builder = PlexURLBuilder(server: server, token: token)
        return (PlexAPI(builder: builder, token: token, clientId: PlexClientIdentifier.current), builder)
    }

    func libraries(for server: PlexServer, token: String) async throws -> [PlexLibrary] {
        let made = makeAPI(server, token)
        return try await PlexProvider(api: made.api, builder: made.builder, token: token).libraries()
    }

    func ping(server: PlexServer, token: String) async -> Bool {
        await makeAPI(server, token).api.ping()
    }
}

/// Purge des téléchargements d'un serveur retiré. `AppContainer` s'y conforme.
@MainActor
protocol PlexServerCleanup: AnyObject {
    func removePlexDownloads(serverId: String)
}

extension AppContainer: PlexServerCleanup {}

enum PlexReachability: Equatable {
    case online, offline, checking
}

struct PlexServerRow: Identifiable, Equatable {
    let server: PlexServer
    var status: PlexReachability = .checking
    var id: String { server.id }
}

enum PlexLibrariesPhase: Equatable {
    case idle            // aucun serveur actif
    case loading
    case loaded
    case empty
    case tokenExpired    // 401/403 ou jeton absent → inviter à reconnecter ce serveur
    case error(String)
}

@MainActor
final class PlexServersViewModel: ObservableObject {
    @Published private(set) var servers: [PlexServerRow] = []
    @Published private(set) var activeServerId: String?
    @Published private(set) var libraries: [PlexLibrary] = []
    @Published private(set) var phase: PlexLibrariesPhase = .idle

    /// `nil` = Plex pas encore câblé dans `AppContainer` (Task 16) : écran cohérent, liste vide.
    private let store: PlexCredentialStore?
    private let backend: PlexServerBackend
    private let center: NotificationCenter
    private var consent: CleartextConsent?
    private var cleanup: PlexServerCleanup?

    /// Branche (une fois) le consentement HTTP et la purge des téléchargements, fournis par la vue
    /// depuis `AppContainer` (inchangé pour les tests qui n'en ont pas besoin).
    func attachCleanup(consent: CleartextConsent?, downloads: PlexServerCleanup?) {
        if self.consent == nil { self.consent = consent }
        if cleanup == nil { cleanup = downloads }
    }

    init(store: PlexCredentialStore?, backend: PlexServerBackend, center: NotificationCenter = .default) {
        self.store = store
        self.backend = backend
        self.center = center
        syncFromStore()
    }

    var activeServer: PlexServer? { servers.first { $0.id == activeServerId }?.server }

    /// Relit les serveurs + l'actif, puis charge les bibliothèques du serveur actif.
    func load() async {
        syncFromStore()
        await loadLibraries()
    }

    /// Rend `id` actif (bascule rapide), signale le rechargement de l'accueil, recharge les bibliothèques.
    func setActive(_ id: String) async {
        guard let store, servers.contains(where: { $0.id == id }) else { return }
        guard store.activeServerId != id else { return }
        store.activeServerId = id
        activeServerId = store.activeServerId
        center.post(name: .plexActiveServerDidChange, object: nil)
        await loadLibraries()
    }

    /// Retire le serveur (et son jeton). S'il était actif, le store bascule sur un autre : on signale
    /// et on recharge.
    func remove(_ id: String) async {
        guard let store else { return }
        let previousActive = store.activeServerId
        let removed = servers.first { $0.id == id }?.server
        store.remove(serverId: id)
        syncFromStore()
        // Loi 25 : consentement HTTP de l'hôte (si plus aucun autre serveur ne le partage), téléchargements
        // `plex:<id>` (fichiers compris) et images en mémoire du serveur retiré.
        if let removed {
            if !PlexDataPurge.hostIsShared(removed.address.host, amongRemaining: servers.map(\.server)),
               let host = removed.address.host {
                consent?.revoke(host: host)
            }
            cleanup?.removePlexDownloads(serverId: id)
        }
        PlexImageMemoryCache.shared.removeAll()
        if previousActive == id {
            center.post(name: .plexActiveServerDidChange, object: nil)
            await loadLibraries()
        }
    }

    /// Teste tous les serveurs en parallèle (ping). Jeton absent = hors ligne.
    func refreshStatus() async {
        guard let store else { return }
        servers = servers.map { PlexServerRow(server: $0.server, status: .checking) }
        let backend = self.backend
        let targets = servers.map { ($0.server, store.token(for: $0.id)) }
        let results = await withTaskGroup(of: (String, Bool).self) { group -> [String: Bool] in
            for (server, token) in targets {
                group.addTask {
                    if let token {
                        let ok = await backend.ping(server: server, token: token)
                        return (server.id, ok)
                    }
                    return (server.id, false)
                }
            }
            var out: [String: Bool] = [:]
            for await (id, ok) in group { out[id] = ok }
            return out
        }
        servers = servers.map {
            PlexServerRow(server: $0.server, status: (results[$0.id] ?? false) ? .online : .offline)
        }
    }

    func loadLibraries() async {
        guard let store, let requested = activeServerId,
              let server = activeServer else {
            libraries = []
            phase = .idle
            return
        }
        guard let token = store.token(for: requested) else {
            libraries = []
            phase = .tokenExpired
            return
        }
        phase = .loading
        do {
            let result = try await backend.libraries(for: server, token: token)
            guard requested == activeServerId else { return }   // bascule entre-temps : résultat périmé
            let movieAndShow = result.filter { $0.type == .movie || $0.type == .show }
            libraries = movieAndShow
            phase = movieAndShow.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch {
            guard requested == activeServerId else { return }
            libraries = []
            if let plex = error as? PlexError {
                phase = plex == .tokenExpired ? .tokenExpired : .error(plex.frenchMessage)
            } else {
                phase = .error(String(localized: "Impossible de charger les bibliothèques."))
            }
        }
    }

    /// Reflète le store, en conservant le statut déjà connu des serveurs encore présents.
    private func syncFromStore() {
        guard let store else {
            servers = []
            activeServerId = nil
            return
        }
        let known = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0.status) })
        servers = store.servers().map { PlexServerRow(server: $0, status: known[$0.id] ?? .checking) }
        activeServerId = store.activeServerId
    }
}

struct PlexServersView: View {
    @StateObject private var vm: PlexServersViewModel
    @State private var pendingRemoval: PlexServer?
    @Environment(\.appContainer) private var container
    private let store: PlexCredentialStore?

    /// Les appelants de prod passent `container.plexStore` ; `store == nil` = doublure/preview.
    init(store: PlexCredentialStore? = nil, backend: PlexServerBackend = LivePlexServerBackend()) {
        self.store = store
        _vm = StateObject(wrappedValue: PlexServersViewModel(store: store, backend: backend))
    }

    var body: some View {
        List {
            serversSection
            librariesSection
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(Text("Serveurs et bibliothèques"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { vm.attachCleanup(consent: container?.consent, downloads: container) }
        .task {
            await vm.load()
            await vm.refreshStatus()
        }
        .refreshable {
            await vm.load()
            await vm.refreshStatus()
        }
        .confirmationDialog(Text("Retirer ce serveur ?"),
                            isPresented: removalBinding,
                            titleVisibility: .visible,
                            presenting: pendingRemoval) { server in
            Button("Retirer", role: .destructive) {
                Task { await vm.remove(server.id) }
            }
            Button("Annuler", role: .cancel) {}
        } message: { _ in
            Text("Le serveur et son jeton seront supprimés de cet appareil.")
        }
    }

    private var removalBinding: Binding<Bool> {
        Binding(get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } })
    }

    // MARK: Serveurs

    private var serversSection: some View {
        Section {
            if vm.servers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "server.rack").font(.largeTitle).foregroundStyle(Theme.accent)
                    Text("Aucun serveur Plex").font(.headline)
                    Text("Ajoute un serveur Plex pour parcourir ta bibliothèque.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
            }
            ForEach(vm.servers) { row in
                serverRow(row)
            }
            if let store {
                NavigationLink {
                    PlexConnectView(store: store)
                } label: {
                    Label("Ajouter un serveur", systemImage: "plus.circle.fill")
                        .foregroundStyle(Theme.accent)
                }
            } else {
                // Plex pas encore câblé (Task 16) : pas de store à alimenter.
                Label("Ajouter un serveur", systemImage: "plus.circle.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHint(Text("Indisponible pour le moment"))
            }
        } header: {
            Text("Serveurs")
        }
    }

    private func serverRow(_ row: PlexServerRow) -> some View {
        let isActive = row.id == vm.activeServerId
        return Button {
            Task { await vm.setActive(row.id) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isActive ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.server.name)         // texte serveur : jamais interprété
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text(row.server.isLocal ? "Local" : "Distant")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                statusDot(row.status)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { pendingRemoval = row.server } label: {
                Label("Retirer", systemImage: "trash")
            }
        }
        .contextMenu {
            Button(role: .destructive) { pendingRemoval = row.server } label: {
                Label("Retirer", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isActive ? String(localized: "Serveur actif") : "")
        .accessibilityHint(isActive ? "" : String(localized: "Active ce serveur"))
    }

    @ViewBuilder
    private func statusDot(_ status: PlexReachability) -> some View {
        switch status {
        case .checking:
            ProgressView().controlSize(.small)
        case .online:
            Image(systemName: "circle.fill").foregroundStyle(.green).font(.caption)
                .accessibilityLabel(Text("En ligne"))
        case .offline:
            Image(systemName: "circle.fill").foregroundStyle(.red).font(.caption)
                .accessibilityLabel(Text("Hors ligne"))
        }
    }

    // MARK: Bibliothèques

    /// Source du serveur actif (jeton lu au Keychain). `nil` si pas de store / serveur / jeton →
    /// `PlexLibraryView` affiche alors un état cohérent. Construction via `PlexActiveAccessFactory`.
    private func activeLibrarySource() -> PlexLibrarySource? {
        guard let store, let id = vm.activeServerId, let server = vm.activeServer,
              let token = store.token(for: id) else { return nil }
        return PlexLibrarySourceFactory.make(server: server, token: token)
    }

    @ViewBuilder
    private var librariesSection: some View {
        if vm.activeServerId != nil {
            Section {
                switch vm.phase {
                case .idle:
                    EmptyView()
                case .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case .loaded:
                    ForEach(vm.libraries) { library in
                        NavigationLink {
                            PlexLibraryView(library: library, source: activeLibrarySource(),
                                            store: store, server: vm.activeServer)
                        } label: {
                            Label {
                                Text(verbatim: library.title)
                            } icon: {
                                Image(systemName: library.type == .movie ? "film" : "tv")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                case .empty, .tokenExpired, .error:
                    PlexStateView(phase: vm.phase.asLoadPhase, context: .serverLibraries, style: .inline,
                                  onRetry: { Task { await vm.loadLibraries() } },
                                  store: store, server: vm.activeServer)
                }
            } header: {
                Text("Bibliothèques")
            }
        }
    }
}
