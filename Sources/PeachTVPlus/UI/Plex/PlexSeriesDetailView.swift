import SwiftUI

// Fiche série Plex (Task 13) : en-tête, sélecteur de saison, épisodes (chargés paresseusement par saison),
// lecture avec reprise, report de progression et téléchargement **par épisode**. Réutilise les
// protocoles/résultats de la fiche film (`PlexMovieSource`, `PlexProgressReporting`,
// `PlexDownloadEnqueuing`, `PlexPlayOutcome`, `PlexDownloadOutcome`).

// MARK: - Contrat injectable

/// Accès dont la fiche série a besoin, en plus de ceux de la fiche film (lecture/DL/progression/images).
/// `PlexProvider` s'y conforme ; les tests injectent une source factice.
protocol PlexSeriesSource: PlexMovieSource {
    func seriesDetail(ratingKey: String) async throws -> (item: PlexItem, seasons: [PlexSeason])?
    func episodes(seasonRatingKey: String) async throws -> [PlexEpisode]
    /// Distribution de la série. Valeur par défaut (extension) : les doublures de test existantes compilent.
    func seriesCast(ratingKey: String) async throws -> [PlexPerson]
}

extension PlexSeriesSource {
    func seriesCast(ratingKey: String) async throws -> [PlexPerson] { [] }
}

extension PlexProvider: PlexSeriesSource {}

// MARK: - Affichage (pur)

/// Libellés d'un épisode (aucun accès réseau, testable).
struct PlexEpisodeDisplay: Equatable {
    let number: Int
    let title: String
    let runtime: String?
    /// Position de reprise formatée (`12:34`), `nil` si rien à reprendre.
    let resumeClock: String?
    /// Vu en entier (au moins une lecture et aucune reprise en cours).
    let isWatched: Bool
    /// Avancement 0…1 si une reprise est en cours, sinon `nil`.
    let progress: Double?

    init(_ episode: PlexEpisode) {
        number = episode.index
        let trimmed = episode.title.trimmingCharacters(in: .whitespacesAndNewlines)
        title = trimmed.isEmpty ? String(localized: "Épisode \(episode.index)") : trimmed
        runtime = PlexMovieDisplay.runtime(ms: episode.durationMs)
        let item = episode.asItem
        let resume = PlexPlaybackURLBuilder.resumeSeconds(for: item)
        resumeClock = resume.map { TimeFormatting.clock($0) }
        isWatched = item.isWatched && resume == nil
        if let resume, let duration = episode.durationMs, duration > 0 {
            progress = min(1, max(0, resume * 1000 / Double(duration)))
        } else {
            progress = nil
        }
    }
}

/// `PlexEpisode` → `PlexItem` (type épisode) : réutilise tout le chemin lecture/DL de la fiche film.
/// (Hors du VM `@MainActor` : appelable depuis les valeurs pures d'affichage.)
extension PlexEpisode {
    var asItem: PlexItem {
        PlexItem(ratingKey: ratingKey, type: .episode, title: title, year: nil, thumbPath: thumbPath,
                 artPath: nil, durationMs: durationMs, viewOffsetMs: viewOffsetMs, viewCount: viewCount,
                 summary: nil, rating: nil)
    }
}

// MARK: - ViewModel

@MainActor
final class PlexSeriesDetailViewModel: ObservableObject {
    @Published private(set) var item: PlexItem
    @Published private(set) var seasons: [PlexSeason] = []
    /// Numéro (`index`) de la saison affichée ; changer via `selectSeason(_:)` (charge ses épisodes).
    @Published private(set) var selectedSeason: Int = 0
    /// La première « vraie » saison n'est auto-sélectionnée qu'une fois : un `reload` ne réécrase pas le choix.
    private var didAutoSelectSeason = false
    @Published private(set) var episodes: [PlexEpisode] = []
    /// Distribution (meilleur effort : un échec laisse la liste vide, sans message).
    @Published private(set) var cast: [PlexPerson] = []
    @Published private(set) var phase: PlexLoadPhase = .loading
    /// État de la liste d'épisodes de la saison choisie (distinct de la fiche).
    @Published private(set) var episodesPhase: PlexLoadPhase = .loading
    @Published private(set) var isPreparingPlayback = false
    @Published private(set) var alertMessage: String?

    private let source: PlexSeriesSource?
    private let serverId: String?
    private var downloader: PlexDownloadEnqueuing?
    private let vlcAvailable: Bool
    private let reporter: PlexProgressReporting?
    /// Épisode en cours de lecture + dernière position (pour le `.stopped` final).
    private var playing: PlexItem?
    private var lastPosition: (seconds: Int, duration: Int?)?

    init(item: PlexItem, source: PlexSeriesSource?, serverId: String?,
         downloader: PlexDownloadEnqueuing? = nil,
         vlcAvailable: Bool = PlexEngineChoice.vlcAvailable) {
        self.item = item
        self.source = source
        self.serverId = serverId
        self.downloader = downloader
        self.vlcAvailable = vlcAvailable
        self.reporter = source?.makeProgressReporter()
        if source == nil {
            phase = .noServer
            episodesPhase = .noServer
        }
    }

    var display: PlexMovieDisplay { PlexMovieDisplay(item) }

    var currentSeason: PlexSeason? { seasons.first { $0.index == selectedSeason } }

    func display(for episode: PlexEpisode) -> PlexEpisodeDisplay { PlexEpisodeDisplay(episode) }

    /// Libellé du sélecteur : titre serveur, sinon « Saison N » / « Épisodes spéciaux » (N = 0).
    func label(for season: PlexSeason) -> String {
        let trimmed = season.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return season.index == 0 ? String(localized: "Épisodes spéciaux") : String(localized: "Saison \(season.index)")
    }

    // MARK: Chargement

    func load() async {
        if phase == .loaded { return }
        await reload()
    }

    /// Relit la fiche + la liste d'épisodes de la saison courante.
    func reload() async {
        guard let source else {
            phase = .noServer
            episodesPhase = .noServer
            return
        }
        if phase != .loaded { phase = .loading }
        do {
            guard let detail = try await source.seriesDetail(ratingKey: item.ratingKey) else {
                phase = .error(String(localized: "Cette fiche est introuvable sur le serveur."))
                return
            }
            item = detail.item
            seasons = Self.ordered(detail.seasons)
            if seasons.isEmpty {
                episodes = []
                phase = .empty
                episodesPhase = .empty
                return
            }
            phase = .loaded
            cast = ((try? await source.seriesCast(ratingKey: item.ratingKey)) ?? []).uniqueByTagKey
            if !didAutoSelectSeason {
                didAutoSelectSeason = true
                // Défaut = première « vraie » saison (saute les « spéciaux » d'index 0) ; `seasons` est
                // non vide ici (garde plus haut). `currentSeason` peut être non nil par défaut (selectedSeason
                // == 0 coïncide avec une saison « spéciaux »), d'où un drapeau plutôt qu'un test de nullité.
                selectedSeason = (seasons.first { $0.index > 0 } ?? seasons[0]).index
            }
            await loadEpisodes()
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            phase = .tokenExpired
            episodesPhase = .tokenExpired
        } catch let error as PlexError {
            phase = .error(error.frenchMessage)
        } catch {
            phase = .error(String(localized: "Impossible de charger la fiche."))
        }
    }

    /// Choisit une saison et charge **ses** épisodes (chargement paresseux).
    func selectSeason(_ n: Int) async {
        guard seasons.contains(where: { $0.index == n }) else { return }
        if n != selectedSeason {
            selectedSeason = n
            episodes = []
        }
        await loadEpisodes()
    }

    /// Relit les épisodes de la saison courante (point de reprise modifié après une lecture).
    func refreshEpisodes() async { await loadEpisodes() }

    private func loadEpisodes() async {
        guard let source, let season = currentSeason else { return }
        let requested = season.index
        if episodes.isEmpty { episodesPhase = .loading }
        do {
            let loaded = try await source.episodes(seasonRatingKey: season.ratingKey)
            // Réponse périmée : l'utilisateur a changé de saison entre-temps.
            guard requested == selectedSeason else { return }
            episodes = Self.cleaned(loaded)
            episodesPhase = episodes.isEmpty ? .empty : .loaded
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            guard requested == selectedSeason else { return }
            episodes = []
            episodesPhase = .tokenExpired
        } catch let error as PlexError {
            guard requested == selectedSeason else { return }
            episodes = []
            episodesPhase = .error(error.frenchMessage)
        } catch {
            guard requested == selectedSeason else { return }
            episodes = []
            episodesPhase = .error(String(localized: "Impossible de charger les épisodes."))
        }
    }

    /// Saisons triées par numéro, sans doublon de numéro (contenu serveur = hostile).
    private static func ordered(_ seasons: [PlexSeason]) -> [PlexSeason] {
        var seen = Set<Int>()
        return seasons.sorted { $0.index < $1.index }.filter { seen.insert($0.index).inserted }
    }

    /// Épisodes triés par numéro (stable), dédoublonnés par `ratingKey`.
    private static func cleaned(_ episodes: [PlexEpisode]) -> [PlexEpisode] {
        var seen = Set<String>()
        let unique = episodes.filter { seen.insert($0.ratingKey).inserted }
        return unique.enumerated()
            .sorted { ($0.element.index, $0.offset) < ($1.element.index, $1.offset) }
            .map(\.element)
    }

    func dismissMessage() { alertMessage = nil }

    // MARK: Images

    func posterURL() -> URL? { imageURL(item.thumbPath, 360, 540) }
    func backdropURL() -> URL? { imageURL(item.artPath, 1280, 720) }
    func thumbURL(for episode: PlexEpisode) -> URL? { imageURL(episode.thumbPath, 320, 180) }
    /// Photo du serveur (transcode), sinon URL absolue `plex.tv` filtrée (sans jeton).
    func photoURL(for person: PlexPerson) -> URL? { imageURL(person.thumbPath, 160, 160) ?? person.remoteThumb }

    private func imageURL(_ path: String?, _ w: Int, _ h: Int) -> URL? {
        guard let path, !path.isEmpty, let source else { return nil }
        return source.imageURL(path: path, width: w, height: h)
    }

    // MARK: Lecture d'un épisode

    /// Même chemin que la fiche film : refuse si le conteneur exige VLC indisponible, sinon requête avec
    /// reprise (`viewOffsetMs` de l'épisode → `startSeconds`). L'URL porte le jeton : jamais journalisée.
    func play(_ episode: PlexEpisode) async -> PlexPlayOutcome {
        guard let source else { return block(String(localized: "Aucun serveur Plex actif.")) }
        let target = episode.asItem
        isPreparingPlayback = true
        defer { isPreparingPlayback = false }
        do {
            guard let part = try await source.mediaPart(for: target) else {
                return block(String(localized: "Aucun fichier à lire pour cet épisode."))
            }
            if let issue = PlexEngineChoice.playbackIssue(ext: part.container, vlcAvailable: vlcAvailable) {
                return block(issue)
            }
            guard let url = try await source.streamURL(for: target) else {
                return block(String(localized: "Aucun fichier à lire pour cet épisode."))
            }
            playing = target
            lastPosition = nil
            return .ready(PlexPlaybackURLBuilder.request(for: target, url: url))
        } catch PlexError.tokenExpired {
            episodesPhase = .tokenExpired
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

    // MARK: Progression

    func playbackProgress(positionSeconds: Int, durationSeconds: Int?) async {
        guard let playing else { return }
        lastPosition = (positionSeconds, durationSeconds)
        await reporter?.report(ratingKey: playing.ratingKey, timeMs: positionSeconds * 1000,
                               durationMs: resolvedDurationMs(durationSeconds, playing), state: .playing)
    }

    /// Fermeture du lecteur : position finale envoyée immédiatement (`.stopped`).
    func playbackDidStop() async {
        guard let playing, let last = lastPosition else {
            self.playing = nil
            return
        }
        self.playing = nil
        lastPosition = nil
        await reporter?.report(ratingKey: playing.ratingKey, timeMs: last.seconds * 1000,
                               durationMs: resolvedDurationMs(last.duration, playing), state: .stopped)
    }

    private func resolvedDurationMs(_ seconds: Int?, _ episode: PlexItem) -> Int {
        if let seconds, seconds > 0 { return seconds * 1000 }
        return episode.durationMs ?? 0
    }

    // MARK: Téléchargement (chemin source-neutre, Task 7)

    var canDownload: Bool { source != nil && serverId != nil }

    /// Clé unique d'un épisode (préfixée par le serveur : deux serveurs peuvent partager un `ratingKey`).
    func downloadKey(for episode: PlexEpisode) -> String {
        "plex:\(serverId ?? "-"):episode:\(episode.ratingKey)"
    }

    func attachDownloader(_ downloader: PlexDownloadEnqueuing?) {
        if self.downloader == nil { self.downloader = downloader }
    }

    /// Titre persisté : « Série · S1É3 · Titre » (aussi lisible dans l'écran Téléchargements).
    func downloadTitle(for episode: PlexEpisode) -> String {
        let season = currentSeason?.index ?? selectedSeason
        let name = episode.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = "S\(season)É\(episode.index)"
        return [item.title, code, name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @discardableResult
    func download(_ episode: PlexEpisode) async -> PlexDownloadOutcome {
        guard let source, let serverId, let downloader else {
            return blockDownload(String(localized: "Téléchargement indisponible pour le moment."))
        }
        let target = episode.asItem
        do {
            guard let part = try await source.mediaPart(for: target), PlexDownloadSource.isDownloadable(part: part),
                  let url = try await source.downloadPartURL(for: target) else {
                return blockDownload(String(localized: "Cet épisode ne peut pas être téléchargé."))
            }
            let ext = part.container.flatMap { $0.isEmpty ? nil : $0 } ?? "mp4"
            downloader.enqueue(contentKey: downloadKey(for: episode),
                               contentType: .series,
                               playlistId: PlexDownloadSource.playlistId(serverId: serverId),
                               title: downloadTitle(for: episode),
                               maskedURL: PlexDownloadSource.maskedURL(for: url),
                               ext: ext,
                               estimatedBytes: 0)
            return .queued
        } catch PlexError.tokenExpired {
            episodesPhase = .tokenExpired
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

/// Fiche d'une série Plex. iPhone : en-tête compact puis liste d'épisodes ; iPad (`regular`) : affiche
/// plus grande et épisodes sur deux colonnes. Fond OLED, jeton jamais affiché.
struct PlexSeriesDetailView: View {
    @StateObject private var vm: PlexSeriesDetailViewModel
    @State private var presentation: PlayerPresentation?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.appContainer) private var container

    private let source: PlexSeriesSource?
    private let store: PlexCredentialStore?
    private let server: PlexServer?

    /// `source` = `nil` tant qu'aucun serveur actif n'est fourni (Task 16 : `AppContainer`).
    init(item: PlexItem, source: PlexSeriesSource? = nil,
         store: PlexCredentialStore? = nil, server: PlexServer? = nil) {
        self.source = source
        self.store = store
        self.server = server
        _vm = StateObject(wrappedValue: PlexSeriesDetailViewModel(item: item, source: source, serverId: server?.id))
    }

    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                banner
                header
                if let summary = vm.display.summary {
                    Text(verbatim: summary).font(.callout).foregroundStyle(.secondary)
                }
                if vm.phase == .loaded {
                    PlexCastRow(people: vm.cast, photoURL: { vm.photoURL(for: $0) }) { person in
                        PlexActorTitlesView(person: person, source: source, store: store, server: server)
                    }
                    episodesSection
                }
            }
            .padding()
            .frame(maxWidth: isRegular ? 1100 : 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(backdrop)
        .background(Theme.background)
        .navigationTitle(Text(verbatim: vm.display.title))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { vm.attachDownloader(container?.downloadManager) }
        .task { await vm.load() }
        .refreshable { await vm.reload() }
        .fullScreenCover(item: $presentation, onDismiss: {
            Task {
                await vm.playbackDidStop()
                await vm.refreshEpisodes()      // les points de reprise ont changé côté serveur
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
            PlexAsyncImage(url: url) { phase in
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
        case .tokenExpired, .error, .noServer, .empty:
            PlexStateView(phase: vm.phase, context: .seriesSeasons, style: .inline,
                          onRetry: { Task { await vm.reload() } },
                          store: store, server: server)
        case .loading:
            ProgressView().frame(maxWidth: .infinity)
        case .loaded:
            EmptyView()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            PosterThumb(posterURL: vm.posterURL()?.absoluteString, plexUncached: true)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: isRegular ? 240 : 120)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: vm.display.title).font(isRegular ? .largeTitle.bold() : .title3.bold())
                if let year = vm.display.year {
                    Text(verbatim: year).font(.caption).foregroundStyle(.secondary)
                }
                if let rating = vm.display.rating {
                    Label(rating, systemImage: "star.fill")
                        .font(.caption).foregroundStyle(Theme.ratingStar)
                        .accessibilityLabel(Text("Note \(rating)"))
                }
                if vm.phase == .loaded, !vm.seasons.isEmpty {
                    Text("\(vm.seasons.count) saison(s)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var episodesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            seasonPicker
            switch vm.episodesPhase {
            case .loading:
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
            case .loaded:
                LazyVGrid(columns: [GridItem(.adaptive(minimum: isRegular ? 460 : 320), spacing: 12)],
                          alignment: .leading, spacing: 12) {
                    ForEach(vm.episodes) { episode in
                        episodeRow(episode)
                    }
                }
            case .empty, .tokenExpired, .error:
                PlexStateView(phase: vm.episodesPhase, context: .seriesEpisodes, style: .inline,
                              onRetry: { Task { await vm.selectSeason(vm.selectedSeason) } },
                              store: store, server: server)
            case .noServer:
                EmptyView()
            }
        }
    }

    private var seasonPicker: some View {
        Menu {
            ForEach(vm.seasons) { season in
                Button {
                    Task { await vm.selectSeason(season.index) }
                } label: {
                    if season.index == vm.selectedSeason {
                        Label(vm.label(for: season), systemImage: "checkmark")
                    } else {
                        Text(verbatim: vm.label(for: season))
                    }
                }
            }
        } label: {
            Label(vm.currentSeason.map { vm.label(for: $0) } ?? String(localized: "Saison"),
                  systemImage: "list.number")
                .font(.headline)
        }
        .tint(Theme.accent)
        .accessibilityHint(Text("Choisit la saison affichée"))
    }

    private func episodeRow(_ episode: PlexEpisode) -> some View {
        let d = vm.display(for: episode)
        return HStack(spacing: 10) {
            Button {
                Task {
                    if case .ready(let request) = await vm.play(episode) {
                        presentation = PlayerPresentation(request: request)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    episodeThumb(episode, progress: d.progress)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "\(d.number). \(d.title)")
                            .font(.subheadline.weight(.semibold)).lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 8) {
                            if let runtime = d.runtime {
                                Text(verbatim: runtime).font(.caption).foregroundStyle(.secondary)
                            }
                            if let clock = d.resumeClock {
                                Text("Reprendre à \(clock)").font(.caption).foregroundStyle(Theme.accent)
                            } else if d.isWatched {
                                Label("Vu", systemImage: "checkmark.circle.fill")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(vm.isPreparingPlayback)
            .accessibilityHint(Text("Lance la lecture de l'épisode"))

            if vm.canDownload, let container {
                DownloadControl(container: container, contentKey: vm.downloadKey(for: episode), compact: true) {
                    Task { await vm.download(episode) }
                }
            }
        }
        .padding(8)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func episodeThumb(_ episode: PlexEpisode, progress: Double?) -> some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(Color(white: 0.14))
            if let url = vm.thumbURL(for: episode) {
                PlexAsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image.resizable().scaledToFill()
                    } else {
                        ProgressView()
                    }
                }
            } else {
                Image(systemName: "play.rectangle").foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let progress {
                GeometryReader { geo in
                    Rectangle().fill(Theme.accent)
                        .frame(width: geo.size.width * progress, height: 3)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .frame(width: isRegular ? 180 : 120)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
