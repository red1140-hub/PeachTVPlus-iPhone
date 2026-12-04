import SwiftUI

// Fiche film Plex (Task 12) : métadonnées, distribution cliquable, lecture (choix moteur + reprise +
// report de progression) et téléchargement hors-ligne.

// MARK: - Contrats injectables

/// Accès dont la fiche film a besoin (en plus de ceux de l'écran acteur). `PlexProvider` s'y conforme ;
/// les tests injectent une source factice. Aucune URL produite ici ne doit être journalisée ni persistée.
protocol PlexMovieSource: PlexActorSource {
    func movieDetail(ratingKey: String) async throws -> (item: PlexItem, cast: [PlexPerson])?
    func mediaPart(for item: PlexItem) async throws -> PlexMediaPart?
    func streamURL(for item: PlexItem) async throws -> URL?
    func downloadPartURL(for item: PlexItem) async throws -> URL?
    /// Rapporteur de progression (état de throttle propre à la fiche).
    func makeProgressReporter() -> PlexProgressReporting
}

extension PlexProvider: PlexMovieSource {}

/// Envoi de progression vers `/:/timeline` (meilleur effort). `PlexProgressReporter` s'y conforme.
protocol PlexProgressReporting: Sendable {
    func report(ratingKey: String, timeMs: Int, durationMs: Int, state: PlexPlaybackState) async
}

extension PlexProgressReporter: PlexProgressReporting {}

/// Mise en file d'un téléchargement (source-neutre). `DownloadManager` s'y conforme.
protocol PlexDownloadEnqueuing {
    func enqueue(contentKey: String, contentType: ContentType, playlistId: String,
                 title: String, maskedURL: String, ext: String, estimatedBytes: Int64)
}

extension DownloadManager: PlexDownloadEnqueuing {}

// MARK: - Affichage (pur)

/// Libellés d'affichage dérivés d'un `PlexItem` (aucun accès réseau, testable).
struct PlexMovieDisplay: Equatable {
    let title: String
    let year: String?
    let runtime: String?
    let rating: String?
    let summary: String?
    let isWatched: Bool
    /// Position de reprise formatée (`12:34`), `nil` si rien à reprendre.
    let resumeClock: String?

    init(_ item: PlexItem) {
        title = item.title
        year = item.year.map { String($0) }
        runtime = Self.runtime(ms: item.durationMs)
        rating = (item.rating ?? 0) > 0 ? String(format: "%.1f", item.rating ?? 0) : nil
        let trimmed = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        summary = trimmed.isEmpty ? nil : trimmed
        isWatched = item.isWatched
        resumeClock = PlexPlaybackURLBuilder.resumeSeconds(for: item).map { TimeFormatting.clock($0) }
    }

    /// `1 h 52 min` / `52 min` ; `nil` si durée absente ou nulle.
    static func runtime(ms: Int?) -> String? {
        guard let ms, ms > 0 else { return nil }
        let minutes = max(1, ms / 60_000)
        let h = minutes / 60, m = minutes % 60
        if h == 0 { return "\(m) min" }
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }
}

enum PlexPlayOutcome: Equatable {
    case ready(PlaybackRequest)
    /// Lecture refusée : message FR à afficher (format exigeant VLC indisponible, fichier absent, panne…).
    case blocked(String)
}

enum PlexDownloadOutcome: Equatable {
    case queued
    case blocked(String)
}

// MARK: - ViewModel

@MainActor
final class PlexMovieDetailViewModel: ObservableObject {
    @Published private(set) var item: PlexItem
    @Published private(set) var cast: [PlexPerson] = []
    @Published private(set) var phase: PlexLoadPhase = .loading
    @Published private(set) var isPreparingPlayback = false
    /// Message FR à présenter (lecture/téléchargement impossibles). Effacé par `dismissMessage()`.
    @Published private(set) var alertMessage: String?

    private let source: PlexMovieSource?
    private let serverId: String?
    private var downloader: PlexDownloadEnqueuing?
    private let vlcAvailable: Bool
    private let reporter: PlexProgressReporting?
    private var lastPosition: (seconds: Int, duration: Int?)?

    /// `item` = élément de la liste (affiché tout de suite) ; `load()` l'enrichit (résumé, distribution).
    /// `source == nil` = aucun serveur actif / Plex pas câblé (Task 16).
    init(item: PlexItem, source: PlexMovieSource?, serverId: String?,
         downloader: PlexDownloadEnqueuing? = nil,
         vlcAvailable: Bool = PlexEngineChoice.vlcAvailable) {
        self.item = item
        self.source = source
        self.serverId = serverId
        self.downloader = downloader
        self.vlcAvailable = vlcAvailable
        self.reporter = source?.makeProgressReporter()
        if source == nil { phase = .noServer }
    }

    var display: PlexMovieDisplay { PlexMovieDisplay(item) }

    // MARK: Chargement

    func load() async {
        if phase == .loaded { return }
        await reload()
    }

    /// Relit la fiche (aussi après une lecture : le point de reprise a changé côté serveur).
    func reload() async {
        guard let source else {
            phase = .noServer
            return
        }
        if phase != .loaded { phase = .loading }
        do {
            if let detail = try await source.movieDetail(ratingKey: item.ratingKey) {
                item = detail.item
                cast = Self.uniqueCast(detail.cast)
                phase = .loaded
            } else {
                phase = .error(String(localized: "Cette fiche est introuvable sur le serveur."))
            }
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            phase = .tokenExpired
        } catch let error as PlexError {
            phase = .error(error.frenchMessage)
        } catch {
            phase = .error(String(localized: "Impossible de charger la fiche."))
        }
    }

    /// Distribution : un même acteur peut apparaître plusieurs fois (rôles multiples) → une pastille.
    private static func uniqueCast(_ people: [PlexPerson]) -> [PlexPerson] {
        var seen = Set<String>()
        return people.filter { seen.insert($0.tagKey).inserted }
    }

    func dismissMessage() { alertMessage = nil }

    // MARK: Images

    func posterURL() -> URL? { imageURL(item.thumbPath, 360, 540) }
    func backdropURL() -> URL? { imageURL(item.artPath, 1280, 720) }
    func photoURL(for person: PlexPerson) -> URL? { imageURL(person.thumbPath, 160, 160) }

    private func imageURL(_ path: String?, _ w: Int, _ h: Int) -> URL? {
        guard let path, !path.isEmpty, let source else { return nil }
        return source.imageURL(path: path, width: w, height: h)
    }

    // MARK: Lecture

    /// Prépare la lecture : refuse proprement si le conteneur exige VLC et qu'il est indisponible
    /// (Review Focus #4), sinon construit la requête **avec la reprise** (`startSeconds`). L'URL porte
    /// le jeton : elle n'est ni journalisée ni persistée. (Asynchrone : l'URL exige un appel réseau.)
    func play() async -> PlexPlayOutcome {
        guard let source else { return block(String(localized: "Aucun serveur Plex actif.")) }
        isPreparingPlayback = true
        defer { isPreparingPlayback = false }
        do {
            guard let part = try await source.mediaPart(for: item) else {
                return block(String(localized: "Aucun fichier à lire pour ce film."))
            }
            if let issue = PlexEngineChoice.playbackIssue(ext: part.container, vlcAvailable: vlcAvailable) {
                return block(issue)
            }
            guard let url = try await source.streamURL(for: item) else {
                return block(String(localized: "Aucun fichier à lire pour ce film."))
            }
            lastPosition = nil
            return .ready(PlexPlaybackURLBuilder.request(for: item, url: url))
        } catch PlexError.tokenExpired {
            phase = .tokenExpired
            return block(PlexError.tokenExpired.frenchMessage)
        } catch let error as PlexError {
            return block(error.frenchMessage)
        } catch {
            return block(String(localized: "Impossible de lancer la lecture."))
        }
    }

    private func block(_ message: String) -> PlexPlayOutcome {
        alertMessage = message
        return .blocked(message)
    }

    // MARK: Progression (§4.14)

    /// Appelé par `PlayerView.onProgress` (throttlé ~5 s côté lecteur ; le reporter re-throttle à 10 s).
    func playbackProgress(positionSeconds: Int, durationSeconds: Int?) async {
        lastPosition = (positionSeconds, durationSeconds)
        await reporter?.report(ratingKey: item.ratingKey, timeMs: positionSeconds * 1000,
                               durationMs: resolvedDurationMs(durationSeconds), state: .playing)
    }

    /// Fermeture du lecteur : position finale envoyée **immédiatement** (`.stopped`, jamais throttlé).
    func playbackDidStop() async {
        guard let last = lastPosition else { return }
        lastPosition = nil
        await reporter?.report(ratingKey: item.ratingKey, timeMs: last.seconds * 1000,
                               durationMs: resolvedDurationMs(last.duration), state: .stopped)
    }

    private func resolvedDurationMs(_ seconds: Int?) -> Int {
        if let seconds, seconds > 0 { return seconds * 1000 }
        return item.durationMs ?? 0
    }

    // MARK: Téléchargement (chemin source-neutre, Task 7)

    var canDownload: Bool { source != nil && serverId != nil }

    /// Clé unique (préfixée par le serveur : deux serveurs peuvent partager un `ratingKey`).
    var downloadKey: String { "plex:\(serverId ?? "-"):movie:\(item.ratingKey)" }

    /// Branche le gestionnaire de téléchargements (fourni par la vue ; `AppContainer`, Task 16).
    func attachDownloader(_ downloader: PlexDownloadEnqueuing?) {
        if self.downloader == nil { self.downloader = downloader }
    }

    /// Met le film en file : URL **masquée** (jeton retiré) persistée, jeton réinjecté au transfert.
    /// Direct-play seulement (`PlexDownloadSource.isDownloadable`).
    @discardableResult
    func download() async -> PlexDownloadOutcome {
        guard let source, let serverId, let downloader else {
            return blockDownload(String(localized: "Téléchargement indisponible pour le moment."))
        }
        do {
            guard let part = try await source.mediaPart(for: item), PlexDownloadSource.isDownloadable(part: part),
                  let url = try await source.downloadPartURL(for: item) else {
                return blockDownload(String(localized: "Ce film ne peut pas être téléchargé."))
            }
            let ext = part.container.flatMap { $0.isEmpty ? nil : $0 } ?? "mp4"
            downloader.enqueue(contentKey: downloadKey,
                               contentType: .vod,
                               playlistId: PlexDownloadSource.playlistId(serverId: serverId),
                               title: item.title,
                               maskedURL: PlexDownloadSource.maskedURL(for: url),
                               ext: ext,
                               estimatedBytes: 0)
            return .queued
        } catch PlexError.tokenExpired {
            phase = .tokenExpired
            return blockDownload(PlexError.tokenExpired.frenchMessage)
        } catch let error as PlexError {
            return blockDownload(error.frenchMessage)
        } catch {
            return blockDownload(String(localized: "Impossible de lancer le téléchargement."))
        }
    }

    private func blockDownload(_ message: String) -> PlexDownloadOutcome {
        alertMessage = message
        return .blocked(message)
    }
}

// MARK: - Vue

/// Fiche d'un film Plex. iPhone : affiche + infos en tête puis actions ; iPad (`regular`) : affiche
/// plus grande, infos et actions côte à côte. Fond OLED, jeton jamais affiché.
struct PlexMovieDetailView: View {
    @StateObject private var vm: PlexMovieDetailViewModel
    @State private var presentation: PlayerPresentation?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .body) private var avatarSize: CGFloat = 72

    private let source: PlexMovieSource?
    private let store: PlexCredentialStore?
    private let server: PlexServer?

    /// `source` = `nil` tant qu'aucun serveur actif n'est fourni (Task 16 : `AppContainer`).
    init(item: PlexItem, source: PlexMovieSource? = nil,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.source = source
        self.store = store
        self.server = server
        _vm = StateObject(wrappedValue: PlexMovieDetailViewModel(item: item, source: source, serverId: server?.id))
    }

    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                banner
                header
                actions
                if let summary = vm.display.summary {
                    Text(verbatim: summary).font(.callout).foregroundStyle(.secondary)
                }
                castSection
            }
            .padding()
            .frame(maxWidth: 900, alignment: .leading)    // lisibilité sur iPad large
            .frame(maxWidth: .infinity)
        }
        .background(backdrop)
        .background(Theme.background)
        .navigationTitle(Text(verbatim: vm.display.title))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { vm.attachDownloader(AppContainer.shared?.downloadManager) }
        .task { await vm.load() }
        .refreshable { await vm.reload() }
        .fullScreenCover(item: $presentation, onDismiss: {
            Task {
                await vm.playbackDidStop()
                await vm.reload()       // le point de reprise a changé côté serveur
            }
        }) { p in
            PlayerView(request: p.request,
                       onClose: { presentation = nil },
                       onProgress: { pos, dur in
                           Task { await vm.playbackProgress(positionSeconds: pos, durationSeconds: dur) }
                       })
        }
        .alert(Text("Action impossible"),
               isPresented: Binding(get: { vm.alertMessage != nil },
                                    set: { if !$0 { vm.dismissMessage() } })) {
            Button("OK", role: .cancel) { vm.dismissMessage() }
        } message: {
            Text(verbatim: vm.alertMessage ?? "")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var backdrop: some View {
        if let url = vm.backdropURL() {
            AsyncImage(url: url) { phase in
                if case .success(let image) = phase {
                    image.resizable().scaledToFill().opacity(0.18)
                } else {
                    Color.clear
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var banner: some View {
        switch vm.phase {
        case .tokenExpired:
            VStack(alignment: .leading, spacing: 8) {
                Label("Jeton Plex expiré", systemImage: "key.slash").font(.headline)
                Text("Le jeton Plex est expiré ou invalide.").font(.subheadline).foregroundStyle(.secondary)
                if let store {
                    NavigationLink("Reconnecter ce serveur") {
                        PlexConnectView(store: store, reconnecting: server)
                    }
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
                }
            }
        case .error(let text):
            VStack(alignment: .leading, spacing: 8) {
                Label("Erreur Plex", systemImage: "exclamationmark.triangle").font(.headline)
                Text(verbatim: text).font(.subheadline).foregroundStyle(.secondary)
                Button("Réessayer") { Task { await vm.reload() } }
                    .buttonStyle(.bordered).tint(Theme.accent)
            }
        case .noServer:
            Label("Aucun serveur Plex actif", systemImage: "server.rack")
                .font(.subheadline).foregroundStyle(.secondary)
        case .loading:
            ProgressView().frame(maxWidth: .infinity)
        case .loaded, .empty:
            EmptyView()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            PosterThumb(posterURL: vm.posterURL()?.absoluteString)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: isRegular ? 240 : 120)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: vm.display.title).font(isRegular ? .largeTitle.bold() : .title3.bold())
                metaLine
                if let rating = vm.display.rating {
                    Label(rating, systemImage: "star.fill")
                        .font(.caption).foregroundStyle(Theme.ratingStar)
                        .accessibilityLabel(Text("Note \(rating)"))
                }
                if vm.display.isWatched {
                    Label("Vu", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        let parts = [vm.display.year, vm.display.runtime].compactMap { $0 }
        if !parts.isEmpty {
            Text(verbatim: parts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        let layout = isRegular ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
        return layout {
            Button {
                Task {
                    if case .ready(let request) = await vm.play() {
                        presentation = PlayerPresentation(request: request)
                    }
                }
            } label: {
                if vm.isPreparingPlayback {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let clock = vm.display.resumeClock {
                    Label("Reprendre à \(clock)", systemImage: "play.fill").frame(maxWidth: .infinity)
                } else {
                    Label("Lire", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(vm.isPreparingPlayback || vm.phase == .noServer)

            if vm.canDownload, let container = AppContainer.shared {
                DownloadControl(container: container, contentKey: vm.downloadKey) {
                    Task { await vm.download() }
                }
                .frame(maxWidth: isRegular ? nil : .infinity)
            }
        }
    }

    @ViewBuilder
    private var castSection: some View {
        if !vm.cast.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Distribution").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(vm.cast) { person in
                            NavigationLink {
                                PlexActorTitlesView(person: person, source: source, store: store, server: server)
                            } label: {
                                castCell(person)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private func castCell(_ person: PlexPerson) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(Color(white: 0.12))
                if let url = vm.photoURL(for: person) {
                    AsyncImage(url: url) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        ProgressView()
                    }
                } else {
                    Image(systemName: "person.fill").foregroundStyle(Theme.accent)
                }
            }
            .frame(width: avatarSize, height: avatarSize)
            .clipShape(Circle())
            Text(verbatim: person.tag).font(.caption).lineLimit(2).multilineTextAlignment(.center)
            if let role = person.role, !role.isEmpty {
                Text(verbatim: role).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
            }
        }
        .frame(width: avatarSize + 24)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Affiche les titres de cet acteur"))
    }
}
