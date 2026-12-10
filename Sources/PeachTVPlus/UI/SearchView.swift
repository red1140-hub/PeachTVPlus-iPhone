import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published private(set) var liveResults: [LiveChannel] = []
    @Published private(set) var movieResults: [Movie] = []
    @Published private(set) var seriesResults: [Series] = []
    /// 5 dernières recherches (plus récente d'abord), persistées entre les sessions.
    @Published private(set) var recents: [String] = []

    private let container: AppContainer
    /// Clé de persistance de l'historique (partagée avec la purge loi 25, voir `wipeRecents`).
    static let recentsDefaultsKey = "search.recent"
    private let maxRecents = 5

    init(container: AppContainer) {
        self.container = container
        recents = (UserDefaults.standard.array(forKey: Self.recentsDefaultsKey) as? [String]) ?? []
    }

    func search() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { clear(); return }
        // Recherche FTS5 sur le cache (jamais un filtre mémoire).
        liveResults = (try? container.catalogStore.searchLiveChannels(q)) ?? []
        movieResults = (try? container.catalogStore.searchMovies(q)) ?? []
        seriesResults = (try? container.catalogStore.searchSeries(q)) ?? []
    }

    func clear() {
        liveResults = []; movieResults = []; seriesResults = []
    }

    /// Le bouton « Annuler » apparaît quand la recherche est active (focus clavier ou texte saisi).
    nonisolated static func showsCancel(focused: Bool, query: String) -> Bool { focused || !query.isEmpty }

    var hasResults: Bool { !liveResults.isEmpty || !movieResults.isEmpty || !seriesResults.isEmpty }

    /// Mémorise la recherche courante (à la soumission ou quand un résultat est ouvert).
    func commitRecent() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Ne mémorise pas ce qui ressemble à une URL ou à un identifiant collé par erreur
        // (vie privée / loi 25), et borne la longueur.
        let lower = q.lowercased()
        guard (2...80).contains(q.count),
              !lower.contains("://"),
              !lower.contains("password"),
              !lower.contains("username") else { return }
        recents.removeAll { $0.caseInsensitiveCompare(q) == .orderedSame }
        recents.insert(q, at: 0)
        if recents.count > maxRecents { recents = Array(recents.prefix(maxRecents)) }
        persist()
    }

    /// Applique un terme récent. La recherche part via `.onChange(of: query)` — ne pas
    /// appeler `search()` ici, sinon la requête FTS est exécutée deux fois.
    func apply(_ term: String) { query = term }
    func removeRecent(_ term: String) { recents.removeAll { $0 == term }; persist() }
    func clearRecents() { recents = []; persist() }

    private func persist() { UserDefaults.standard.set(recents, forKey: Self.recentsDefaultsKey) }

    /// Purge totale de l'historique de recherche (déconnexion / dernière liste retirée, loi 25).
    static func wipeRecents() { UserDefaults.standard.removeObject(forKey: recentsDefaultsKey) }

    func liveRequest(_ channel: LiveChannel) async -> PlaybackRequest? {
        await container.liveRequest(for: channel)
    }
    func movieRequest(_ movie: Movie) -> PlaybackRequest? {
        container.activeFactory.map { PlaybackURLBuilder.movie(movie, factory: $0) }
    }
}

struct SearchView: View {
    @StateObject private var vm: SearchViewModel
    @State private var presentation: PlayerPresentation?
    @State private var playbackError = false
    @FocusState private var searchFocused: Bool
    @State private var didAutoFocus = false
    /// Volet Plex (Task 15), additif : `plexVM` est inerte tant que `plex == nil`.
    @StateObject private var plexVM: PlexSearchViewModel
    private let plex: PlexSearchAccess?
    private let container: AppContainer

    /// `plex` = `nil` s'il n'y a pas de serveur Plex actif (`MainShell` passe
    /// `container.plexSearchAccess()`). Défaut = comportement historique.
    init(container: AppContainer, plex: PlexSearchAccess? = nil) {
        self.container = container
        self.plex = plex
        _vm = StateObject(wrappedValue: SearchViewModel(container: container))
        _plexVM = StateObject(wrappedValue: PlexSearchViewModel(entries: plex?.entries ?? []))
    }

    private var queryIsShort: Bool {
        vm.query.trimmingCharacters(in: .whitespaces).count < 2
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchRow
                Divider()
                content
            }
            .navigationTitle("Recherche")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                // Focus + clavier une SEULE fois à la première arrivée. `onAppear` se
                // redéclenchait au retour d'une fiche série (NavigationLink) et rouvrait
                // le clavier alors que l'utilisateur venait de choisir un résultat.
                guard !didAutoFocus else { return }
                didAutoFocus = true
                try? await Task.sleep(for: .milliseconds(300))
                searchFocused = true
            }
            .onChange(of: vm.query) { _ in
                // Borne la saisie (collage) à 100 caractères ; la réaffectation relance onChange.
                if vm.query.count > CatalogStore.maxSearchQueryLength {
                    vm.query = String(vm.query.prefix(CatalogStore.maxSearchQueryLength))
                    return
                }
                vm.search()                          // FTS local : instantané, inchangé
                plexVM.update(query: vm.query)       // Plex : débouncé/annulable, sans effet si inactif
            }
            .fullScreenCover(item: $presentation) { p in
                PlayerView(request: p.request, onClose: { presentation = nil })
            }
            .alert("Lecture impossible", isPresented: $playbackError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Cette chaîne n'est plus dans la playlist ou la playlist est injoignable.")
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Titre", text: $vm.query)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { vm.commitRecent() }
            if !vm.query.isEmpty {
                Button {
                    vm.query = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Effacer la recherche")
            }
        }
        .padding(10)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.leading, 12)
        .padding(.trailing, showsCancel ? 4 : 12)
        .padding(.vertical, 8)
    }

    /// « Annuler » visible dès que la recherche est active (clavier ouvert ou saisie en cours).
    private var showsCancel: Bool { SearchViewModel.showsCancel(focused: searchFocused, query: vm.query) }

    private var searchRow: some View {
        HStack(spacing: 0) {
            searchBar
            if showsCancel {
                Button("Annuler") {
                    searchFocused = false     // ferme le clavier
                    vm.query = ""             // vide la saisie (relance onChange → résultats vidés)
                }
                .padding(.trailing, 12)
                .accessibilityHint("Efface la recherche et ferme le clavier")
            }
        }
    }

    @ViewBuilder private var content: some View {
        if queryIsShort {
            if vm.recents.isEmpty {
                ContentUnavailableView("Rechercher",
                                       systemImage: "magnifyingglass",
                                       description: Text("Chaînes, films et séries par titre."))
            } else {
                recentsList
            }
        } else if !vm.hasResults && !plexVM.hasVisibleContent {
            ContentUnavailableView.search(text: vm.query)
        } else {
            resultsList
        }
    }

    private var recentsList: some View {
        List {
            Section("Recherches récentes") {
                ForEach(vm.recents, id: \.self) { term in
                    Button {
                        searchFocused = false
                        vm.apply(term)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                            Text(term).foregroundStyle(.primary)
                            Spacer()
                        }
                    }
                    .swipeActions {
                        Button("Retirer", role: .destructive) { vm.removeRecent(term) }
                    }
                }
            }
            Section {
                Button("Effacer l'historique", role: .destructive) { vm.clearRecents() }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
    }

    private var resultsList: some View {
        List {
            if !vm.liveResults.isEmpty {
                Section("Direct") {
                    ForEach(vm.liveResults) { channel in
                        Button(channel.name) {
                            vm.commitRecent()
                            Task {
                                if let r = await vm.liveRequest(channel) {
                                    presentation = PlayerPresentation(request: r)
                                } else {
                                    playbackError = true
                                }
                            }
                        }
                    }
                }
            }
            if !vm.movieResults.isEmpty {
                Section("Films") {
                    ForEach(vm.movieResults) { movie in
                        Button(movie.name) {
                            vm.commitRecent()
                            if let r = vm.movieRequest(movie) { presentation = PlayerPresentation(request: r) }
                        }
                    }
                }
            }
            if !vm.seriesResults.isEmpty {
                Section("Séries") {
                    ForEach(vm.seriesResults) { series in
                        NavigationLink {
                            SeriesDetailView(series: series, container: container)
                        } label: {
                            Text(series.name)
                        }
                        .simultaneousGesture(TapGesture().onEnded { vm.commitRecent() })
                    }
                }
            }
            plexSections
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - Plex (Task 15, additif)

    @ViewBuilder private var plexSections: some View {
        if let plex {
            if plex.isMultiServer {
                plexMultiServerSections(plex)
            } else if let only = plex.servers.first {
                // Un seul serveur : rendu strictement historique.
                if !plexVM.plexMovieResults.isEmpty {
                    Section(String(localized: "Plex · Films")) {
                        ForEach(plexVM.plexMovieResults) { item in
                            NavigationLink {
                                PlexMovieDetailView(item: item, source: only.detail,
                                                    store: plex.store, server: only.server)
                            } label: {
                                plexRow(item)
                            }
                            .simultaneousGesture(TapGesture().onEnded { vm.commitRecent() })
                        }
                    }
                }
                if !plexVM.plexSeriesResults.isEmpty {
                    Section(String(localized: "Plex · Séries")) {
                        ForEach(plexVM.plexSeriesResults) { item in
                            NavigationLink {
                                PlexSeriesDetailView(item: item, source: only.detail,
                                                     store: plex.store, server: only.server)
                            } label: {
                                plexRow(item)
                            }
                            .simultaneousGesture(TapGesture().onEnded { vm.commitRecent() })
                        }
                    }
                }
            }
            plexStatusSection
        }
    }

    // MARK: - Plex multi-serveurs (D3)

    /// Une section par serveur (déjà triées par nom), films puis séries ; identité des rangées =
    /// `serverId + ratingKey`. Chaque fiche s'ouvre avec le provider/serveur de SA section.
    @ViewBuilder private func plexMultiServerSections(_ plex: PlexSearchAccess) -> some View {
        ForEach(plexVM.state.sections) { section in
            if let access = plex.server(withId: section.serverId) {
                Section {
                    ForEach(section.rows) { row in
                        NavigationLink {
                            if row.isShow {
                                PlexSeriesDetailView(item: row.item, source: access.detail,
                                                     store: plex.store, server: access.server)
                            } else {
                                PlexMovieDetailView(item: row.item, source: access.detail,
                                                    store: plex.store, server: access.server)
                            }
                        } label: {
                            plexMultiRow(row)
                        }
                        .simultaneousGesture(TapGesture().onEnded { vm.commitRecent() })
                    }
                } header: {
                    // Nom de serveur = donnée hostile : jamais interprété.
                    Text(verbatim: String(localized: "Plex · \(section.serverName)"))
                }
            }
        }
        plexMultiFooters
    }

    private func plexMultiRow(_ row: PlexSearchRow) -> some View {
        HStack(spacing: 10) {
            Image(systemName: row.isShow ? "tv" : "film")
                .foregroundStyle(.secondary)
                .accessibilityLabel(row.isShow ? String(localized: "Série") : String(localized: "Film"))
            plexRow(row.item)
        }
    }

    /// Pied discret : serveurs muets (si au moins un a répondu) + jetons expirés (lien « Corriger »).
    @ViewBuilder private var plexMultiFooters: some View {
        let state = plexVM.state
        let expired = state.tokenExpiredServers
        if state.okCount >= 1, state.unreachableCount > 0 || !expired.isEmpty {
            Section {
                if state.unreachableCount > 0 {
                    Text(verbatim: state.unreachableCount == 1
                         ? String(localized: "1 serveur Plex n'a pas répondu")
                         : String(localized: "\(state.unreachableCount) serveurs Plex n'ont pas répondu"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(Array(expired.enumerated()), id: \.offset) { _, entry in
                    NavigationLink {
                        PlexServersView(store: plex?.store)
                    } label: {
                        Label {
                            Text(verbatim: String(localized: "Jeton expiré pour \(entry.serverName). Corriger"))
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .font(.footnote).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func plexRow(_ item: PlexItem) -> some View {
        HStack {
            Text(verbatim: item.title)          // titre serveur = donnée hostile : affiché tel quel
            if let year = item.year {
                Spacer()
                Text(verbatim: String(year)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Indicateur discret : chargement en cours, ou erreur Plex (les résultats locaux restent intacts).
    @ViewBuilder private var plexStatusSection: some View {
        switch plexVM.phase {
        case .loading:
            Section(String(localized: "Plex")) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Recherche Plex…").font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        case .tokenExpired:
            Section(String(localized: "Plex")) {
                NavigationLink {
                    PlexServersView(store: plex?.store)
                } label: {
                    Label(String(localized: "Jeton Plex expiré. Corriger"), systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
        case .error(let message):
            Section(String(localized: "Plex")) {
                Text(verbatim: message).font(.footnote).foregroundStyle(.secondary)
            }
        case .idle, .loaded:
            EmptyView()
        }
    }
}
