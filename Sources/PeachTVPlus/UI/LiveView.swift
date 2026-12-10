import SwiftUI

@MainActor
final class LiveViewModel: ObservableObject {
    @Published var categories: [Category] = []
    /// Liste paginée (Xtream : pages de 100 ; M3U : pages de 300), mutée uniquement sur le MainActor ;
    /// lectures SQL hors du main actor (`CatalogStore.offMain`). Les chaînes masquées sont filtrées à
    /// l'affichage mais l'offset SQL compte les lignes brutes (voir `PagedList`).
    @Published private(set) var paged = PagedList<LiveChannel>(pageSize: LiveViewModel.xtreamPageSize)
    /// Nombre de chaînes de la catégorie (masquées incluses) ; `nil` tant qu'inconnu.
    @Published private(set) var totalCount: Int?
    /// La lecture d'une page a échoué (pied de liste : « Réessayer »).
    @Published private(set) var loadFailed = false
    @Published var selectedCategoryId: String?
    @Published var isLoading = false
    @Published var syncError: String?
    @Published private(set) var favoriteIds: Set<String> = []
    /// Ids des favoris Direct dans l'ordre manuel (`sortOrder ASC, addedAt DESC`), masqués inclus.
    @Published private(set) var favoriteOrder: [String] = []
    /// Échec de persistance d'un Monter/Descendre (alerte « Réessayer » côté vue).
    @Published var reorderFailed = false
    @Published private(set) var hiddenIds: Set<String> = []
    /// EPG du jour par chaîne, chargé **à la demande** quand la ligne apparaît (jamais en bloc).
    @Published private(set) var epgByChannel: [String: [EpgProgramme]] = [:]
    private var epgLoading: Set<String> = []

    /// Catégories synthétiques : « Favoris » et « Toutes » (ids sentinelles).
    static let favoritesCategoryId = "__fav__"
    static let allId = "__all__"
    nonisolated static let xtreamPageSize = 100
    nonisolated static let m3uPageSize = 300

    private let container: AppContainer
    private var hasLoaded = false
    init(container: AppContainer) { self.container = container }

    private var playlistId: String? { container.repository.activePlaylist?.id }

    var channels: [LiveChannel] { paged.items }
    var hasMore: Bool { paged.hasMore }
    /// Spinner plein écran : synchro ou 1re page en cours, rien à montrer encore.
    var showsInitialSpinner: Bool { (isLoading || paged.isLoading) && paged.items.isEmpty }

    private func readCategories() async -> [Category] {
        (try? await container.catalogStore.offMain { try $0.categories(type: .live) }) ?? []
    }

    func loadInitial() async {
        guard !hasLoaded else { return }
        isLoading = true
        defer { isLoading = false }
        var cats = await readCategories()
        if cats.isEmpty {
            await container.catalogSync.sync()          // décodage + écriture hors main actor
            syncError = container.catalogSync.lastError
            cats = await readCategories()
        }
        categories = cats
        loadFavHidden()
        if selectedCategoryId == nil {
            selectedCategoryId = favoriteIds.isEmpty ? Self.defaultLiveCategory(cats)?.id
                                                     : Self.favoritesCategoryId
        }
        reloadChannels()
        if !cats.isEmpty { hasLoaded = true }   // on réessaie au prochain affichage si échec
        // Liste M3U : le cache GRDB affiche le Direct tout de suite, mais la table d'URLs de flux
        // (mémoire seule) est vide après un relancement → on la remplit en tâche de fond. Les
        // sites de lecture la rechargent aussi à la demande (`AppContainer.liveRequest`).
        if !cats.isEmpty, container.isM3uActive, container.m3u.isTableEmpty {
            Task { await container.catalogSync.sync() ; syncError = container.catalogSync.lastError }
        }
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        await container.catalogSync.sync()
        syncError = container.catalogSync.lastError
        categories = await readCategories()
        loadFavHidden()
        epgByChannel = [:]
        reloadChannels()
    }

    func select(_ id: String?) {
        selectedCategoryId = id
        epgByChannel = [:]            // changement de catégorie → on relâche l'EPG en cache
        reloadChannels()
    }

    /// Charge l'EPG d'une chaîne **une seule fois** (idempotent), quand sa ligne apparaît.
    func loadEpg(for channel: LiveChannel) async {
        let id = channel.id
        if epgByChannel[id] != nil || epgLoading.contains(id) { return }
        epgLoading.insert(id)
        let progs = await container.repository.fullEpg(streamId: id)
        epgByChannel[id] = progs.sorted { ($0.start ?? .distantPast) < ($1.start ?? .distantPast) }
        epgLoading.remove(id)
    }

    /// Au retour du lecteur : les favoris/masquées ont pu changer via l'appui long.
    /// Pas de remise à zéro de la liste (on garderait ni le défilement ni les pages chargées) :
    /// les masquées sont retirées sur place, « Favoris » est recomposé depuis la mémoire.
    func refreshState() {
        loadFavHidden()
        applyFavoriteAndHiddenChangesInPlace()
    }

    private func applyFavoriteAndHiddenChangesInPlace() {
        if isFavoritesSelected {
            let byId = Dictionary(paged.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let visible = favoriteOrder.compactMap { byId[$0] }.filter { !hiddenIds.contains($0.id) }
            paged.replaceAll(visible)
            totalCount = visible.count
        } else {
            paged.removeAll { hiddenIds.contains($0.id) }
        }
    }

    private func loadFavHidden() {
        guard let pid = playlistId else { favoriteIds = []; favoriteOrder = []; hiddenIds = []; return }
        let favs = ((try? container.catalogStore.favorites(playlistId: pid, contentType: .live)) ?? []).map(\.itemId)
        favoriteOrder = favs
        favoriteIds = Set(favs)
        hiddenIds = (try? container.catalogStore.hiddenStreamIds(playlistId: pid)) ?? []
    }

    private func reloadChannels() {
        // Xtream : pages de 100. M3U : playlists jusqu'à 60 000 chaînes → pages de 300 (tri par
        // nom conservé ; à valider en recette sur une très grande playlist).
        paged.reset(pageSize: container.isM3uActive ? Self.m3uPageSize : Self.xtreamPageSize)
        totalCount = nil
        loadFailed = false
        if isFavoritesSelected {
            if let ticket = paged.beginLoad() { loadFavorites(ticket: ticket) }
        } else {
            loadNextPage()
        }
    }

    // MARK: Pagination

    /// Une des dernières chaînes de la liste est apparue → page suivante (si elle existe).
    func loadMoreIfNeeded(current channel: LiveChannel) {
        guard paged.shouldLoadMore(whenAppearing: channel.id) else { return }
        loadNextPage()
    }

    /// Pied de liste visible / bouton « Réessayer ».
    func loadNextPageIfPossible() { loadNextPage() }

    private func loadNextPage() {
        if isFavoritesSelected { return }     // « Favoris » : résolution par ids, d'un coup
        guard let ticket = paged.beginLoad() else { return }
        loadFailed = false
        let store = container.catalogStore
        let cid: String? = (selectedCategoryId == Self.allId) ? nil : selectedCategoryId
        let size = paged.pageSize
        let offset = ticket.offset
        Task { [self] in
            do {
                let result = try await store.offMain { store -> LivePageResult in
                    let page = try store.liveChannels(categoryId: cid, limit: size, offset: offset)
                    var total: Int?
                    if offset == 0 { total = try store.liveChannelCount(categoryId: cid) }
                    return LivePageResult(channels: page, total: total)
                }
                guard let added = paged.finishLoad(ticket, page: result.channels,
                                                   include: { !hiddenIds.contains($0.id) }) else { return }
                if let total = result.total { totalCount = total }
                // Rien d'ajouté (page entière masquée / doublons) → aucun `onAppear` à venir :
                // on enchaîne (borné par la fin du catalogue : la page courte arrête tout).
                if added == 0, paged.hasMore { loadNextPage() }
            } catch {
                paged.failLoad(ticket)
                if ticket.generation == paged.generation { loadFailed = true }
                RedactingLogger.error("Lecture du catalogue (Direct) échouée — \(error)")
            }
        }
    }

    /// « Favoris » : résolution directe par ids (aucune troncature : une chaîne favorite au-delà du
    /// rang 5000 n'apparaissait sinon pas) ; ordre = ordre manuel des favoris. Hors main actor.
    private func loadFavorites(ticket: PageTicket) {
        let store = container.catalogStore
        let order = favoriteOrder
        Task { [self] in
            do {
                let found = try await store.offMain { try $0.liveChannels(ids: order) }
                guard ticket.generation == paged.generation else { return }
                let byId = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let visible = order.compactMap { byId[$0] }.filter { !hiddenIds.contains($0.id) }
                paged.replaceAll(visible)
                totalCount = visible.count
            } catch {
                paged.failLoad(ticket)
                if ticket.generation == paged.generation { loadFailed = true }
                RedactingLogger.error("Lecture des chaînes favorites échouée — \(error)")
            }
        }
    }

    /// La grille horaire n'existe que si la source a un EPG (Xtream). M3U : liste simple.
    nonisolated static func showsGuideGrid(isM3uActive: Bool) -> Bool { !isM3uActive }

    func isFavorite(_ c: LiveChannel) -> Bool { favoriteIds.contains(c.id) }

    func toggleFavorite(_ c: LiveChannel) {
        guard let pid = playlistId else { return }
        if favoriteIds.contains(c.id) {
            try? container.catalogStore.removeFavorite(playlistId: pid, contentType: .live, itemId: c.id)
        } else {
            try? container.catalogStore.addFavorite(playlistId: pid, contentType: .live,
                                                    itemId: c.id, name: c.name, posterURL: c.iconURL)
        }
        refreshState()
    }

    /// Menu Monter/Descendre : actif uniquement dans la catégorie « Favoris ».
    var isFavoritesSelected: Bool { selectedCategoryId == Self.favoritesCategoryId }
    func canMoveUp(_ c: LiveChannel) -> Bool { isFavoritesSelected && channels.first?.id != c.id }
    func canMoveDown(_ c: LiveChannel) -> Bool { isFavoritesSelected && channels.last?.id != c.id }

    /// Échange la chaîne avec son voisin **visible**, puis réécrit le rang dense 1..n sur **tous** les
    /// favoris Direct de la liste (masqués inclus → pas de doublon de rang, contrairement à Android).
    func moveFavorite(_ c: LiveChannel, up: Bool) {
        guard isFavoritesSelected, let pid = playlistId,
              let vi = channels.firstIndex(where: { $0.id == c.id }) else { return }
        let ni = up ? vi - 1 : vi + 1
        guard channels.indices.contains(ni),
              let a = favoriteOrder.firstIndex(of: c.id),
              let b = favoriteOrder.firstIndex(of: channels[ni].id) else { return }
        var order = favoriteOrder
        order.swapAt(a, b)
        do {
            try container.catalogStore.reorderFavorites(playlistId: pid, contentType: .live,
                                                        orderedItemIds: order)
        } catch {
            reorderFailed = true
        }
        refreshState()
    }

    func hide(_ c: LiveChannel) {
        guard let pid = playlistId else { return }
        try? container.catalogStore.hide(playlistId: pid, streamId: c.id)
        refreshState()
    }

    /// Catégories du menu : « Favoris » (si favoris), « Toutes », puis les catégories réelles.
    var menuCategories: [Category] {
        var out: [Category] = []
        if !favoriteIds.isEmpty {
            out.append(Category(id: Self.favoritesCategoryId, name: "★ Favoris", contentType: .live))
        }
        out.append(Category(id: Self.allId, name: "Toutes les chaînes", contentType: .live))
        out.append(contentsOf: categories)
        return out
    }

    var selectedCategoryName: String {
        if selectedCategoryId == Self.favoritesCategoryId { return "★ Favoris" }
        if selectedCategoryId == nil || selectedCategoryId == Self.allId { return "Toutes les chaînes" }
        return categories.first { $0.id == selectedCategoryId }?.name ?? String(localized: "Catégorie")
    }

    /// Catégorie par défaut = **« Québec » exact** (nom nettoyé des emojis/accents == « quebec »),
    /// sinon une catégorie contenant « quebec », sinon la première. Reprise du `defaultQuebecCategory`
    /// Android — évite de tomber sur « Radio Québec ».
    static func defaultLiveCategory(_ cats: [Category]) -> Category? {
        func clean(_ s: String) -> String {
            s.lowercased()
                .folding(options: .diacriticInsensitive, locale: .current)
                .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        }
        return cats.first { clean($0.name) == "quebec" }
            ?? cats.first { clean($0.name).contains("quebec") }
            ?? cats.first
    }
}

/// Page de chaînes lue hors main actor (+ total de la catégorie à la 1re page).
private struct LivePageResult: Sendable {
    let channels: [LiveChannel]
    let total: Int?
}

/// Identifiable pour présenter le lecteur Direct à partir d'un **index** dans la liste filtrée —
/// permet le changement de chaîne au glissé horizontal (voir `LivePlayerView`).
struct LivePresentation: Identifiable {
    let id = UUID()
    let index: Int
}

struct LiveView: View {
    @StateObject private var vm: LiveViewModel
    @State private var presentation: LivePresentation?     // lecture Direct (par index)
    @State private var catchup: PlayerPresentation?        // rattrapage lancé depuis une case
    @State private var infoProg: ProgrammeInfo?            // détails d'une émission (feuille)
    @State private var pendingCatchup: PlaybackRequest?    // rattrapage à lancer APRÈS fermeture de la feuille
    @State private var pendingPlayIndex: Int?              // « Regarder en direct » à lancer APRÈS fermeture
    @Environment(\.horizontalSizeClass) private var hSize
    private let container: AppContainer

    init(container: AppContainer) {
        self.container = container
        _vm = StateObject(wrappedValue: LiveViewModel(container: container))
    }

    /// Colonne de chaînes plus large sur iPad / paysage, compacte sur iPhone portrait.
    private var columnWidth: CGFloat { hSize == .regular ? 190 : 122 }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !vm.categories.isEmpty {
                    CategoryDropdown(selectedName: vm.selectedCategoryName,
                                     entries: vm.menuCategories,
                                     selectedId: vm.selectedCategoryId,
                                     onSelect: { vm.select($0) })
                    Divider()
                }
                content
            }
            .toolbar(.hidden, for: .navigationBar)
            .task { await vm.loadInitial() }
            .alert("Réorganisation impossible", isPresented: $vm.reorderFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("L'ordre des favoris n'a pas pu être enregistré. Réessayez.")
            }
            .fullScreenCover(item: $presentation, onDismiss: { vm.refreshState() }) { p in
                LivePlayerView(channels: vm.channels, startIndex: p.index,
                               container: container, onClose: { presentation = nil })
            }
            .fullScreenCover(item: $catchup) { p in
                PlayerView(request: p.request, onClose: { catchup = nil })
            }
            .sheet(item: $infoProg, onDismiss: {
                // Lancé APRÈS la fermeture de la feuille : évite qu'un plein écran présenté
                // pendant la fermeture soit ignoré par SwiftUI. (Un seul des deux est posé.)
                if let i = pendingPlayIndex { pendingPlayIndex = nil; presentation = LivePresentation(index: i) }
                else if let r = pendingCatchup { pendingCatchup = nil; catchup = PlayerPresentation(request: r) }
            }) { info in
                programmeSheet(info)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if vm.showsInitialSpinner {
            ProgressView("Chargement du catalogue…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.channels.isEmpty {
            emptyState
        } else {
            VStack(spacing: 0) {
                // Compteur exact seulement s'il n'y a aucune chaîne masquée (le total SQL les inclut).
                if let total = vm.totalCount, vm.hiddenIds.isEmpty {
                    Text(ResultCountLabel.text(total))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 4)
                }
                if LiveViewModel.showsGuideGrid(isM3uActive: container.isM3uActive) {
                    guideGrid
                } else {
                    plainChannelList
                }
            }
        }
    }

    // MARK: Liste simple (source sans EPG : M3U) — une ligne pleine largeur par chaîne

    /// M3U n'a pas d'EPG : la grille horaire (canevas 24 h, `fullEpg` toujours vide) n'a aucun sens
    /// et n'afficherait que des lignes vides. Liste simple, tri par nom (déjà fait par le catalogue).
    private var plainChannelList: some View {
        List {
            ForEach(vm.channels) { channel in
            Button {
                if let idx = vm.channels.firstIndex(of: channel) {
                    presentation = LivePresentation(index: idx)
                }
            } label: {
                HStack(spacing: 12) {
                    ChannelLogo(url: channel.iconURL)
                        .frame(width: 40, height: 40)
                    Text(verbatim: channel.name)      // nom de playlist = donnée hostile : affiché tel quel
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if vm.isFavorite(channel) {
                        Image(systemName: "star.fill")
                            .foregroundStyle(Theme.ratingStar)
                            .accessibilityLabel("Favori")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { channelMenu(channel) }
            .onAppear { vm.loadMoreIfNeeded(current: channel) }
            }
            // Pied de liste : filet de sécurité du déclenchement par ligne (voir `pagingFooter`).
            pagingFooter(autoLoad: true)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .refreshable { await vm.refresh() }
    }

    // MARK: Grille façon téléviseur — chaînes à gauche, axe de temps PARTAGÉ à droite

    /// Échelle : largeur par minute + hauteur fixe d'une ligne (colonne gauche et lignes droite alignées).
    private var pxPerMinute: CGFloat { 3 }
    private var rowHeight: CGFloat { 66 }

    /// Fenêtre = la journée courante (00:00 → 24:00). Les cases sont positionnées à leur heure
    /// réelle → axe **partagé** par toutes les chaînes, et le trait « maintenant » est vertical
    /// et cohérent d'une ligne à l'autre.
    private func dayStart() -> Date { Calendar.current.startOfDay(for: Date()) }
    private func xPos(_ date: Date, from start: Date) -> CGFloat {
        CGFloat(date.timeIntervalSince(start) / 60) * pxPerMinute
    }

    private var guideGrid: some View {
        let start = dayStart()
        let canvasW = CGFloat(24 * 60) * pxPerMinute      // 24 h
        let nowX = xPos(Date(), from: start)
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        channelColumn
                        Divider()
                        ScrollView(.horizontal, showsIndicators: true) {
                            LazyVStack(spacing: 0) {
                                ForEach(vm.channels) { channel in
                                    timelineRow(channel, start: start, canvasW: canvasW, nowX: nowX)
                                    Divider().frame(width: canvasW)
                                }
                            }
                        }
                    }
                    // Non paresseux : pas d'auto-chargement ici (il partirait dès l'affichage) ;
                    // le déclenchement vient de l'apparition des dernières lignes.
                    pagingFooter(autoLoad: false)
                }
            }
            .refreshable { await vm.refresh() }
            .onAppear { proxy.scrollTo("now", anchor: .center) }   // ouvre sur l'heure actuelle
        }
    }

    // MARK: Colonne de chaînes (gauche, toujours visible — ne défile pas horizontalement)

    private var channelColumn: some View {
        LazyVStack(spacing: 0) {
            ForEach(vm.channels) { channel in
                channelCell(channel)
                    .frame(width: columnWidth, height: rowHeight)
                    .background(Color(white: 0.06))
                    .onAppear { vm.loadMoreIfNeeded(current: channel) }
                Divider().frame(width: columnWidth)
            }
        }
        .frame(width: columnWidth)
    }

    /// Cellule chaîne compacte (hauteur fixe) : logo + nom déroulant + badge archive ;
    /// **tap = regarder**, appui long = favori / cacher.
    private func channelCell(_ channel: LiveChannel) -> some View {
        Button {
            if let idx = vm.channels.firstIndex(of: channel) {
                presentation = LivePresentation(index: idx)
            }
        } label: {
            HStack(spacing: 6) {
                ChannelLogo(url: channel.iconURL)
                    .frame(width: 34, height: 34)
                    .overlay(alignment: .topTrailing) {
                        if vm.isFavorite(channel) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 8)).foregroundStyle(Theme.ratingStar)
                                .padding(1.5).background(.black.opacity(0.6), in: Circle())
                                .offset(x: 3, y: -3)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    MarqueeText(text: channel.name, font: .caption2)
                    if channel.hasArchive {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 8)).foregroundStyle(Theme.archiveBadge)
                            .accessibilityLabel("Rattrapage disponible")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { channelMenu(channel) }
    }

    @ViewBuilder private func channelMenu(_ channel: LiveChannel) -> some View {
            Button {
                vm.toggleFavorite(channel)
            } label: {
                Label(vm.isFavorite(channel) ? "Retirer des favoris" : "Ajouter aux favoris",
                      systemImage: vm.isFavorite(channel) ? "star.slash" : "star")
            }
            if vm.isFavoritesSelected {
                Button {
                    vm.moveFavorite(channel, up: true)
                } label: {
                    Label("Monter", systemImage: "arrow.up")
                }
                .disabled(!vm.canMoveUp(channel))
                Button {
                    vm.moveFavorite(channel, up: false)
                } label: {
                    Label("Descendre", systemImage: "arrow.down")
                }
                .disabled(!vm.canMoveDown(channel))
            }
            Button(role: .destructive) {
                vm.hide(channel)
            } label: {
                Label("Cacher la chaîne", systemImage: "eye.slash")
            }
    }

    // MARK: Ligne horaire d'une chaîne (cases positionnées par le temps + trait « maintenant »)

    /// Cases positionnées à leur heure réelle sur un canevas de largeur fixe (`canvasW`) partagé
    /// par toutes les chaînes. EPG chargé à la demande quand la ligne apparaît. Le trait
    /// « maintenant » est dessiné par ligne (donc continu d'une ligne à l'autre).
    private func timelineRow(_ channel: LiveChannel, start: Date, canvasW: CGFloat, nowX: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            if let progs = vm.epgByChannel[channel.id] {
                ForEach(progs) { prog in
                    if let f = cellFrame(prog, start: start, canvasW: canvasW) {
                        programmeChip(prog, channel: channel, isNow: EpgFormat.isNow(prog))
                            .frame(width: f.width, height: rowHeight - 6)
                            .offset(x: f.x, y: 3)
                    }
                }
            } else {
                ProgressView().offset(x: max(2, nowX - 10), y: rowHeight / 2 - 10)
            }
            Rectangle().fill(Theme.liveNow).frame(width: 2, height: rowHeight)
                .offset(x: nowX).allowsHitTesting(false)
            if channel.id == vm.channels.first?.id {
                // Ancre d'auto-scroll : placée à sa VRAIE position de layout (x = nowX via un
                // espaceur), car `.offset` ne déplace que le rendu → `scrollTo` doit viser le layout.
                HStack(spacing: 0) {
                    Color.clear.frame(width: nowX, height: 1)
                    Color.clear.frame(width: 1, height: 1).id("now")
                }
                .frame(width: canvasW, height: 1, alignment: .leading)
                .allowsHitTesting(false)
            }
        }
        .frame(width: canvasW, height: rowHeight, alignment: .topLeading)
        .clipped()
        .task(id: channel.id) { await vm.loadEpg(for: channel) }
        .onAppear { vm.loadMoreIfNeeded(current: channel) }
    }

    /// Pied de liste : « Réessayer » après un échec de page, sinon spinner tant qu'il reste des pages.
    /// `autoLoad` : déclenche la page suivante à l'apparition (liste paresseuse seulement).
    @ViewBuilder private func pagingFooter(autoLoad: Bool) -> some View {
        if vm.loadFailed {
            VStack(spacing: 8) {
                Text("Chargement de la suite impossible.").font(.footnote).foregroundStyle(.secondary)
                Button("Réessayer") { vm.loadNextPageIfPossible() }
            }
            .frame(maxWidth: .infinity).padding()
        } else if vm.hasMore {
            ProgressView()
                .frame(maxWidth: .infinity).padding()
                .accessibilityLabel("Chargement de la suite")
                .onAppear { if autoLoad { vm.loadNextPageIfPossible() } }
        }
    }

    /// Position + largeur d'une case selon son heure (nil si hors fenêtre ou bornes inconnues).
    private func cellFrame(_ prog: EpgProgramme, start: Date, canvasW: CGFloat) -> (x: CGFloat, width: CGFloat)? {
        guard let s = prog.start, let e = prog.end else { return nil }
        let x0 = max(0, xPos(s, from: start))
        let x1 = min(canvasW, xPos(e, from: start))
        guard x1 > x0 else { return nil }
        return (x0, max(2, x1 - x0))
    }

    /// Case d'émission : plage horaire + titre ; surlignée si **en cours**. Tap → feuille de détails.
    private func programmeChip(_ prog: EpgProgramme, channel: LiveChannel, isNow: Bool) -> some View {
        Button {
            infoProg = ProgrammeInfo(prog: prog, channel: channel)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(EpgFormat.timeRange(prog))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isNow ? Theme.liveNow : .secondary)
                Text(prog.title.isEmpty ? "(Sans titre)" : prog.title)
                    .font(.caption).lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(isNow ? Theme.liveNow.opacity(0.18) : Color.white.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isNow ? Theme.liveNow : Color.white.opacity(0.08),
                            lineWidth: isNow ? 1.5 : 0.5)
            )
            .clipped()
        }
        .buttonStyle(.plain)
    }

    /// Feuille de détails d'une émission : réutilise `EpgProgrammeRow` (horaire, EN COURS,
    /// titre, résumé, **Rattrapage**, **IMDb**). Le rattrapage ferme la feuille et lance le lecteur.
    private func programmeSheet(_ info: ProgrammeInfo) -> some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        if let idx = vm.channels.firstIndex(of: info.channel) { pendingPlayIndex = idx }
                        infoProg = nil
                    } label: {
                        Label("Regarder en direct", systemImage: "play.fill")
                    }
                    .tint(Theme.accent)
                }
                EpgProgrammeRow(prog: info.prog, channel: info.channel, container: container,
                                onCatchup: { req in pendingCatchup = req; infoProg = nil })
            }
            .listStyle(.plain)
            .navigationTitle(info.channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fermer") { infoProg = nil } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var emptyState: some View {
        if vm.loadFailed {
            ContentUnavailableView {
                Label("Lecture du catalogue impossible", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Le catalogue local n'a pas pu être lu.")
            } actions: {
                Button("Réessayer") { vm.loadNextPageIfPossible() }
            }
        } else if let error = vm.syncError {
            ContentUnavailableView {
                Label("Catalogue indisponible", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Réessayer") { Task { await vm.refresh() } }
            }
        } else {
            ContentUnavailableView {
                Label("Aucune chaîne", systemImage: "tv")
            } description: {
                Text(container.isM3uActive ? "Cette playlist M3U ne contient aucune chaîne pour le moment."
                                           : "Tirez pour rafraîchir le catalogue.")
            } actions: {
                Button("Réessayer") { Task { await vm.refresh() } }
            }
        }
    }
}

/// Détails d'une émission à présenter en feuille (depuis une case de la grille Direct).
struct ProgrammeInfo: Identifiable {
    let id = UUID()
    let prog: EpgProgramme
    let channel: LiveChannel
}

/// Logo de chaîne (icône distante `iconURL`), repli sur une icône TV.
struct ChannelLogo: View {
    let url: String?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color(white: 0.12))
            // Allowlist de schéma (http/https) : le logo vient d'un serveur/playlist (donnée hostile).
            if let u = url.flatMap({ URL(string: $0) }), URLGuard.isPlayable(u) {
                AsyncImage(url: u) { image in
                    image.resizable().scaledToFit().padding(4)
                } placeholder: {
                    Image(systemName: "tv").foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "tv").foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
