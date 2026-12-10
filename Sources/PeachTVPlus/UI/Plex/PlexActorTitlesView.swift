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
    /// Bio / dates / photo du service de métadonnées Plex. `nil` tant que non reçu, ou si l'utilisateur n'a
    /// pas activé l'option (aucun appel externe) : l'en-tête n'affiche alors que photo + nom.
    @Published private(set) var profile: PlexPersonProfile?
    @Published private(set) var isLoadingProfile = false

    let person: PlexPerson
    private var profiles: PlexPersonProfiling?
    private var profileAttempted = false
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

    /// Branche le service de profils (injecté depuis l'`AppContainer` par la vue). Une seule fois.
    func attachProfiles(_ service: PlexPersonProfiling?) {
        if profiles == nil { profiles = service }
    }

    /// Bio + dates : **meilleur effort**, jamais d'erreur affichée. Aucun appel si l'option est désactivée,
    /// si aucun jeton de compte n'est mémorisé ou si la personne n'a pas d'identifiant de métadonnées.
    func loadProfile() async {
        guard !profileAttempted, let profiles, profiles.isEnabled,
              let key = person.metadataKey, PlexPeopleAPI.isValidTagKey(key) else { return }
        profileAttempted = true
        isLoadingProfile = true
        let result = await profiles.profile(tagKey: key)
        isLoadingProfile = false
        if !Task.isCancelled { profile = result }
    }

    /// Photo : serveur (transcode) > URL absolue `plex.tv` du rôle > photo du service. Sans jeton si distante.
    func headerPhotoURL(size: Int) -> URL? {
        imageURL(for: person.thumbPath, width: size, height: size) ?? person.remoteThumb ?? profile?.thumbURL
    }

    /// Ligne « Né(e) le … (N ans) » / « Décédé(e) le … » (UTC), `nil` sans date.
    func datesLine(now: Date = Date()) -> String? {
        guard let profile else { return nil }
        return PlexPersonDates.line(birthday: profile.birthday, deathday: profile.deathday, now: now)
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

/// Fiche d'un acteur : en-tête (photo, nom, dates, biographie) puis grille des titres du serveur ;
/// depuis cette liste on rouvre une fiche film ou série. Bio + dates ne s'affichent que si l'utilisateur
/// a activé l'option (Réglages) ET mémorisé un jeton de compte ; sinon photo + filmographie seulement.
struct PlexActorTitlesView: View {
    @StateObject private var vm: PlexActorTitlesViewModel
    @State private var bioExpanded = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.appContainer) private var container
    @ScaledMetric(relativeTo: .body) private var phoneAvatar: CGFloat = 88
    @ScaledMetric(relativeTo: .body) private var padAvatar: CGFloat = 120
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

    private var isRegular: Bool { sizeClass == .regular }
    private var avatarSize: CGFloat { isRegular ? padAvatar : phoneAvatar }

    var body: some View {
        content
            .background(Theme.background)
            .navigationTitle(Text(verbatim: vm.person.tag))   // texte serveur : jamais interprété
            .navigationBarTitleDisplayMode(.inline)
            .task { await vm.load() }
            .task {
                // Attache AVANT de charger, dans le même contexte : `.onAppear` et `.task` n'ont pas d'ordre garanti.
                vm.attachProfiles(container?.plexPeople)
                await vm.loadProfile()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch vm.phase {
        case .noServer, .tokenExpired:
            PlexStateView(phase: vm.phase, context: .actorTitles,
                          onRetry: { Task { await vm.reload() } },
                          store: store, server: server)
        case .loading, .loaded, .empty, .error:
            scrollContent
        }
    }

    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                switch vm.phase {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
                case .loaded:
                    Text("Dans ta bibliothèque Plex (\(vm.titles.count))").font(.headline)
                    LazyVGrid(columns: PosterGrid.columns, spacing: 12) {
                        ForEach(vm.titles) { item in cell(item) }
                    }
                default:   // vide / erreur : l'en-tête reste affiché
                    PlexStateView(phase: vm.phase, context: .actorTitles, style: .inline,
                                  onRetry: { Task { await vm.reload() } },
                                  store: store, server: server)
                }
            }
            .padding(12)
        }
        .refreshable { await vm.reload() }
    }

    // MARK: En-tête

    private var header: some View {
        let layout = isRegular ? AnyLayout(HStackLayout(alignment: .top, spacing: 20))
                               : AnyLayout(VStackLayout(alignment: .center, spacing: 12))
        return layout {
            avatar
            VStack(alignment: isRegular ? .leading : .center, spacing: 8) {
                Text(verbatim: vm.person.tag).font(.title2.bold())
                    .multilineTextAlignment(isRegular ? .leading : .center)
                if let line = vm.datesLine() {
                    Text(verbatim: line).font(.subheadline).foregroundStyle(.secondary)
                }
                biography
            }
            .frame(maxWidth: .infinity, alignment: isRegular ? .leading : .center)
        }
    }

    private var avatar: some View {
        ZStack {
            Circle().fill(Color(white: 0.12))
            if let url = vm.headerPhotoURL(size: 240) {
                PlexAsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        ProgressView()
                    }
                }
            } else {
                Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(Theme.accent)
            }
        }
        .frame(width: avatarSize, height: avatarSize)
        .clipShape(Circle())
        .accessibilityHidden(true)     // le nom est lu
    }

    @ViewBuilder
    private var biography: some View {
        if let summary = vm.profile?.summary {
            // Le service de métadonnées est un hôte tiers : texte affiché tel quel (verbatim), jamais interprété.
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: summary)
                    .font(.callout)
                    .lineLimit(bioExpanded ? nil : 5)
                if summary.count > Self.collapsedBioThreshold {
                    Button(bioExpanded ? "Réduire" : "Lire la suite") { bioExpanded.toggle() }
                        .font(.callout.weight(.semibold))
                        .tint(Theme.accent)
                        .accessibilityLabel(Text(bioExpanded ? "Réduire la biographie" : "Lire la suite de la biographie"))
                }
            }
            .accessibilityElement(children: .contain)
        } else if vm.isLoadingProfile {
            ProgressView().controlSize(.small)     // ≤ 6 s (délai du service), puis disparaît
        }
    }

    /// Au-delà, la bio dépasse probablement 5 lignes : on propose « Lire la suite ».
    private static let collapsedBioThreshold = 220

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
