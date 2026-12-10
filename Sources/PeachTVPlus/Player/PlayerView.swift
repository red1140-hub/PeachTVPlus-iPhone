import SwiftUI
import UIKit
import Combine

/// Ce qu'on demande au lecteur d'ouvrir. Construit par l'appelant (chaîne Live, film, épisode,
/// rattrapage) à partir d'une URL déjà fabriquée par `XtreamURLFactory` (M1).
struct PlaybackRequest: Equatable {
    let url: URL
    let title: String
    let isLive: Bool
    var subtitle: String? = nil
    var profile: BufferProfile = .default
    /// Reprise : position de départ en secondes (VOD). `nil` = début. Renseigné par Plex
    /// (`viewOffset`) ; honoré par `PlayerView` (`effectiveResume`) : un seul `seek` une fois la lecture
    /// prête et la durée connue (jamais avant la préparation).
    var startSeconds: Double? = nil
}

/// Programme EPG « maintenant / ensuite » à afficher en surimpression (optionnel).
struct NowNext: Equatable {
    let now: String
    let next: String?
}

/// Écran lecteur plein écran (M3b). Pilote un `PlaybackCoordinator` (bascule AVPlayer↔VLC +
/// retry), superpose les contrôles, et route **tous** les gestes via `PlayerGestureArbiter`
/// (un seul routeur, leçon Android). La grille EPG 12 h et l'intégration au shell relèvent de M5.
struct PlayerView: View {

    let request: PlaybackRequest
    var nowNext: NowNext? = nil
    var onClose: () -> Void = {}
    /// Direct uniquement : glissement horizontal → ±1 chaîne. L'appelant change la chaîne courante.
    var onChangeChannel: (Int) -> Void = { _ in }
    /// Direct : logo de la chaîne, affiché dans le bandeau 5 s au (re)lancement d'une chaîne.
    var channelLogoURL: String? = nil
    /// Direct : ouvre le guide horaire (rattrapage). Si nil, aucun bouton guide n'est affiché.
    var onShowGuide: (() -> Void)? = nil
    /// VOD : appelé **une fois** quand la lecture arrive à la fin (état `.ended`, émis par les deux
    /// moteurs). Utilisé pour l'enchaînement automatique des épisodes.
    var onEnded: () -> Void = {}
    /// Épisodes : boutons « Préc. / Suiv. » dans la barre du haut. nil = aucun (comportement existant).
    var episodeControls: EpisodeControls? = nil
    /// VOD : position (s) où reprendre. Appliquée **une seule fois**, quand la durée est connue et la
    /// lecture prête ; ignorée si elle tombe à moins de 10 s de la fin (contenu considéré comme vu).
    var resumeAt: Double? = nil
    /// VOD : progression (position, durée) — throttlée (~5 s) + un dernier appel à la fermeture.
    var onProgress: ((_ positionSeconds: Int, _ durationSeconds: Int?) -> Void)? = nil

    @StateObject private var coordinator = PlaybackCoordinator()
    /// Fournit le consentement HTTP recontrôlé par le coordinateur (URL Plex `http` à jeton). `nil`
    /// hors shell (previews/tests) ⇒ aucun recontrôle.
    @Environment(\.appContainer) private var container
    /// Unique propriétaire de « Lecture en cours » + commandes écran verrouillé.
    @StateObject private var nowPlaying = NowPlayingController()
    @StateObject private var volume = SystemVolumeController()
    @ObservedObject private var cast = CastManager.shared
    @State private var wasCasting = false
    @State private var resizeMode: PlayerResizeMode = .fit

    @State private var controlsVisible = true
    @State private var hideWorkItem: DispatchWorkItem?
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing = false
    @State private var showChannelBadge = false
    @State private var showHelp = false
    @State private var endedFired = false
    @State private var resumeApplied = false
    @State private var lastProgressReport: Date = .distantPast

    // HUD volume/luminosité
    @State private var hud: HUD?
    @State private var dragSide: PlayerGestureArbiter.Side?
    @State private var baselineBrightness: Double = 0
    @State private var baselineVolumeHUD: Double = 0.5

    private enum HUD: Equatable { case volume(Double), brightness(Double) }

    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                VideoSurfaceView(coordinator: coordinator)
                    .ignoresSafeArea()

                // MPVolumeView masqué : permet de régler le volume système réel.
                SystemVolumeHost(controller: volume)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)

                gestureLayer(size: geo.size)

                if controlsVisible {
                    controlsOverlay(isLandscape: geo.size.width > geo.size.height)
                        .transition(.opacity)
                }

                if request.isLive, showChannelBadge {
                    channelBadge.transition(.opacity)
                }

                if isBuffering {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white)
                        .scaleEffect(1.4)
                }

                if let hud {
                    hudOverlay(hud)
                }

                if cast.isConnected {
                    CastOverlay(cast: cast)
                }

                if case let .failed(error) = coordinator.state, !error.isSilent {
                    errorOverlay(error)
                }
            }
        }
        .statusBarHidden(true)
        .onAppear {
            baselineBrightness = Double(UIScreen.main.brightness)
            coordinator.consent = container?.consent
            if cast.isConnected {
                // Session Cast déjà active (zapping / épisode suivant) : on envoie le nouveau média
                // au récepteur sans relancer la lecture locale.
                wasCasting = true
                loadCastMediaIfAllowed()
            } else {
                coordinator.play(url: request.url, isLive: request.isLive, profile: request.profile)
            }
            configureNowPlaying()
            scheduleAutoHide()
            if request.isLive { showChannelBadgeTemporarily() }
        }
        .onChange(of: request) { _ in configureNowPlaying() }   // zapping / épisode suivant sans recréer la vue
        .onChange(of: nowNext) { _ in nowPlaying.updateSubtitle(request.subtitle ?? nowNext?.now) }
        .onDisappear {
            reportProgress(force: true)
            coordinator.stop()
            nowPlaying.tearDown()   // après l'arrêt du moteur : efface infos, commandes, session audio
            // Fermeture du lecteur : on arrête le média sur le téléviseur (session gardée).
            if cast.isConnected { cast.stopMedia() }
        }
        .onChange(of: cast.state) { newState in
            if newState == .connected, !wasCasting {
                wasCasting = true
                coordinator.pause()
                loadCastMediaIfAllowed()
            } else if newState != .connected, wasCasting {
                // Fin de la diffusion : le lecteur local reprend (relance, utile surtout en Direct).
                wasCasting = false
                coordinator.play(url: request.url, isLive: request.isLive, profile: request.profile)
            }
        }
        .onReceive(ticker) { _ in
            coordinator.recheckConsent()    // révocation du consentement HTTP pendant la lecture
            if cast.isConnected, cast.isPlaying, castConsentError != nil {
                cast.stopMedia()            // consentement révoqué pendant une diffusion Cast
            }
            refreshProgress()
            nowPlaying.refresh(force: false)   // au plus toutes les 10 s (ou durée enfin connue)
        }
        .onChange(of: coordinator.state) { newState in
            nowPlaying.refresh(force: true)    // rate 1/0 + temps écoulé à chaque changement d'état
            if newState == .ended { fireEndedOnce() }
        }
        .sheet(isPresented: $showHelp) { helpSheet }
    }

    // MARK: - Dérivés d'état

    private var isBuffering: Bool {
        switch coordinator.state {
        case .preparing, .buffering: return true
        default: return false
        }
    }

    private var isPlaying: Bool { coordinator.state == .playing }

    // MARK: - Overlay de contrôles

    private func controlsOverlay(isLandscape: Bool) -> some View {
        VStack(spacing: 0) {
            topBar(isLandscape: isLandscape)
            Spacer()
            centerControls
            Spacer()
            if !request.isLive { bottomScrubber }
        }
        .padding()
        .background(
            LinearGradient(colors: [.black.opacity(0.6), .clear, .black.opacity(0.6)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
    }

    private func topBar(isLandscape: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Fermer le lecteur")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    if request.isLive { liveBadge }
                    Text(request.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                if let sub = request.subtitle ?? nowNext?.now {
                    Text(sub)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                if let next = nowNext?.next {
                    Text("Ensuite : \(next)")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)

            if let episodeControls, !request.isLive { episodeButtons(episodeControls) }
            if !request.isLive { trackMenu }
            // Format d'image : VOD toujours ; Direct seulement en paysage (comme Android).
            if !request.isLive || isLandscape { resizeButton }
            airPlayButton
            if cast.isAvailable { castButton }
            helpButton

            if request.isLive, let onShowGuide {
                Button(action: onShowGuide) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Guide horaire")
            }
        }
    }

    /// Boutons épisode précédent / suivant (désactivés aux extrémités de la liste).
    private func episodeButtons(_ c: EpisodeControls) -> some View {
        HStack(spacing: 4) {
            Button { c.previous() } label: {
                Label("Préc.", systemImage: "chevron.left")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(c.hasPrevious ? 1 : 0.35))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 6)
            }
            .disabled(!c.hasPrevious)
            .accessibilityLabel("Épisode précédent")

            Button { c.next() } label: {
                Label("Suiv.", systemImage: "chevron.right")
                    .labelStyle(TrailingIconLabelStyle())
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(c.hasNext ? 1 : 0.35))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 6)
            }
            .disabled(!c.hasNext)
            .accessibilityLabel("Épisode suivant")
        }
    }

    /// Sélecteur **audio / sous-titres** (VOD). Lit les pistes du moteur courant à l'ouverture
    /// du menu ; les pistes AVPlayer se chargent peu après « prêt à lire », d'où le repli.
    private var trackMenu: some View {
        Menu {
            let audio = coordinator.audioTracks
            let subs = coordinator.subtitleTracks
            if audio.isEmpty && subs.isEmpty {
                Text("Aucune piste disponible")
            } else {
                if !audio.isEmpty {
                    Section("Audio") {
                        ForEach(audio) { t in
                            Button { coordinator.selectAudioTrack(t.id) } label: {
                                trackLabel(t.name, selected: coordinator.currentAudioTrackId == t.id)
                            }
                        }
                    }
                }
                Section("Sous-titres") {
                    Button { coordinator.selectSubtitleTrack(nil) } label: {
                        trackLabel("Désactivés", selected: coordinator.currentSubtitleTrackId == nil)
                    }
                    ForEach(subs) { t in
                        Button { coordinator.selectSubtitleTrack(t.id) } label: {
                            trackLabel(t.name, selected: coordinator.currentSubtitleTrackId == t.id)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Audio et sous-titres")
    }

    @ViewBuilder private func trackLabel(_ name: String, selected: Bool) -> some View {
        if selected { Label(name, systemImage: "checkmark") } else { Text(name) }
    }

    private var helpButton: some View {
        Button { showHelp = true } label: {
            Image(systemName: "info.circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Aide : gestes")
    }

    /// Bouton **format d'image** : cycle Ajusté → Zoom → Rempli (l'icône reflète le mode courant).
    private var resizeButton: some View {
        Button {
            resizeMode = resizeMode.next
            coordinator.setResizeMode(resizeMode)
            scheduleAutoHide()
        } label: {
            Image(systemName: resizeMode.systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("Format d'image : \(resizeMode.label)")
    }

    /// Bouton **AirPlay** natif (routes système : Apple TV, enceintes…). Visible en Direct comme en
    /// VOD — l'AVPlayer route automatiquement dès qu'une destination est choisie (external playback).
    private var airPlayButton: some View {
        AirPlayButton()
            .frame(width: 44, height: 44)
            .accessibilityLabel("AirPlay")
    }

    /// Bouton **Google Cast** (Chromecast), à côté d'AirPlay. Absent si GoogleCast n'est pas dispo.
    private var castButton: some View {
        CastButton()
            .frame(width: 44, height: 44)
            .accessibilityLabel("Chromecast")
    }

    /// Feuille d'aide : rend visibles les gestes « invisibles » du lecteur.
    private var helpSheet: some View {
        NavigationStack {
            List {
                Section("Gestes du lecteur") {
                    gestureRow("hand.tap", "Toucher l'écran", "Afficher ou masquer les contrôles")
                    gestureRow("speaker.wave.2", "Glisser haut/bas à droite", "Régler le volume")
                    gestureRow("sun.max", "Glisser haut/bas à gauche", "Régler la luminosité")
                    if request.isLive {
                        gestureRow("arrow.left.arrow.right", "Glisser gauche/droite", "Chaîne précédente / suivante")
                    } else {
                        gestureRow("slider.horizontal.3", "Barre de progression", "Avancer ou reculer dans la vidéo")
                    }
                }
            }
            .navigationTitle("Aide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showHelp = false } } }
        }
        .presentationDetents([.medium])
    }

    private func gestureRow(_ icon: String, _ title: String, _ subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 30).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var liveBadge: some View {
        Text("EN DIRECT")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.red, in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel("En direct")
    }

    private var centerControls: some View {
        Button {
            togglePlayPause()
        } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 44))
                .foregroundStyle(.white)
                .frame(width: 80, height: 80)
        }
        .accessibilityLabel(isPlaying ? "Pause" : "Lecture")
        .opacity(isBuffering ? 0 : 1)
    }

    private var bottomScrubber: some View {
        HStack(spacing: 10) {
            Text(TimeFormatting.clock(currentTime))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white)
            Slider(
                value: Binding(
                    get: { duration > 0 ? currentTime : 0 },
                    set: { currentTime = $0 }
                ),
                in: 0...max(duration, 1),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        coordinator.seek(to: currentTime)
                        scheduleAutoHide()
                    }
                }
            )
            .tint(.orange)
            Text(TimeFormatting.clock(duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    // MARK: - HUD volume / luminosité

    private func hudOverlay(_ hud: HUD) -> some View {
        let (icon, value): (String, Double) = {
            switch hud {
            case let .volume(v):     return ("speaker.wave.2.fill", v)
            case let .brightness(v): return ("sun.max.fill", v)
            }
        }()
        return VStack(spacing: 10) {
            Image(systemName: icon).font(.title2).foregroundStyle(.white)
            ProgressView(value: value)
                .progressViewStyle(.linear)
                .tint(.white)
                .frame(width: 140)
        }
        .padding(20)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Overlay d'erreur

    private func errorOverlay(_ error: PlaybackError) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text(error.title)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            Text(error.message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Button(error.action) { handleErrorAction(error) }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
        }
        .padding(28)
        .frame(maxWidth: 360)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 20))
        .padding()
    }

    /// Erreur de consentement HTTP pour l'URL réellement castée (variante HLS comprise) ; `nil` = OK.
    /// Ne vise que les URL `http` à jeton Plex (fail-open sans consentement injecté).
    private var castConsentError: PlaybackError? {
        PlaybackConsentGuard.blockingError(for: CastMediaPlan.make(for: request).url,
                                           consent: container?.consent)
    }

    /// Charge le média sur le récepteur sauf si le consentement HTTP est révoqué (le jeton ne part pas).
    private func loadCastMediaIfAllowed() {
        guard castConsentError == nil else {
            cast.stopMedia()
            return
        }
        cast.loadCurrentMedia(request: request, artworkURL: channelLogoURL)
    }

    private func handleErrorAction(_ error: PlaybackError) {
        switch error.kind {
        case .accessDenied, .schemeRejected, .unsupportedFormat, .unreadableContainer, .cleartextBlocked:
            onClose()   // définitif : l'action ramène en arrière
        default:
            coordinator.play(url: request.url, isLive: request.isLive, profile: request.profile)
        }
    }

    // MARK: - Gestes (routés par PlayerGestureArbiter)

    private func gestureLayer(size: CGSize) -> some View {
        let arbiter = PlayerGestureArbiter(isLive: request.isLive)
        return Color.clear
            .contentShape(Rectangle())
            .onTapGesture { toggleControls() }
            .gesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in onDragChanged(value, size: size, arbiter: arbiter) }
                    .onEnded { value in onDragEnded(value, size: size, arbiter: arbiter) }
            )
    }

    private func onDragChanged(_ value: DragGesture.Value, size: CGSize,
                               arbiter: PlayerGestureArbiter) {
        let horizontal = abs(value.translation.width) > abs(value.translation.height)
        guard !horizontal else { return }   // l'horizontal (chaîne) est traité à la fin

        if dragSide == nil {
            dragSide = value.startLocation.x < size.width / 2 ? .left : .right
            baselineBrightness = Double(UIScreen.main.brightness)
            baselineVolumeHUD = Double(volume.current)
        }
        guard let side = dragSide else { return }

        let delta = Double(-value.translation.height / max(size.height, 1))   // haut = +
        switch arbiter.resolve(.verticalDrag(side: side, delta: delta)) {
        case let .adjustBrightness(d):
            let v = min(1, max(0, baselineBrightness + d))
            UIScreen.main.brightness = CGFloat(v)
            hud = .brightness(v)
        case let .adjustVolume(d):
            let v = min(1, max(0, baselineVolumeHUD + d))
            volume.set(Float(v))     // MPVolumeView masqué → volume système réel
            hud = .volume(v)
        default:
            break
        }
    }

    private func onDragEnded(_ value: DragGesture.Value, size: CGSize,
                             arbiter: PlayerGestureArbiter) {
        let horizontal = abs(value.translation.width) > abs(value.translation.height)
        if horizontal {
            let delta = Double(value.translation.width / max(size.width, 1))
            if case let .changeChannel(step) = arbiter.resolve(.horizontalDrag(delta: delta)) {
                onChangeChannel(step)
            }
        } else if case let .volume(v) = hud {
            baselineVolumeHUD = v
        }
        dragSide = nil
        // Laisse le HUD un court instant puis l'efface.
        let work = DispatchWorkItem { withAnimation { hud = nil } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    // MARK: - Contrôles : visibilité & lecture

    private func configureNowPlaying() {
        nowPlaying.configure(coordinator: coordinator, title: request.title,
                             subtitle: request.subtitle ?? nowNext?.now, isLive: request.isLive, artworkURL: channelLogoURL)
    }

    private func togglePlayPause() {
        if isPlaying { coordinator.pause() } else { coordinator.resume() }
        scheduleAutoHide()
    }

    private func toggleControls() {
        withAnimation { controlsVisible.toggle() }
        if controlsVisible { scheduleAutoHide() }
    }

    private func scheduleAutoHide() {
        hideWorkItem?.cancel()
        guard controlsVisible else { return }
        let work = DispatchWorkItem {
            guard !isScrubbing else { return }
            withAnimation { controlsVisible = false }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 7, execute: work)
    }

    private func refreshProgress() {
        guard !request.isLive, !isScrubbing else { return }
        if let d = coordinator.durationSeconds { duration = d }
        if let t = coordinator.currentTimeSeconds { currentTime = t }
        applyResumeIfReady()
        reportProgress(force: false)
        // La fin de lecture (.ended) est émise par les deux moteurs (AVPlayer via
        // AVPlayerItemDidPlayToEndTime, VLC nativement) et gérée par `.onChange(of: coordinator.state)`.
    }

    /// Point de reprise effectif : `resumeAt` (Xtream, position locale) prime ; sinon `request.startSeconds`
    /// (Plex : `viewOffset` serveur). Les deux `nil` (Live, Xtream sans reprise) ⇒ comportement inchangé.
    private var effectiveResume: Double? { resumeAt ?? request.startSeconds }

    /// Reprise : un seul seek, après que l'item est prêt (état `.playing`) et la durée connue.
    private func applyResumeIfReady() {
        guard !resumeApplied, let target = effectiveResume else { return }
        guard duration > 0, coordinator.state == .playing else { return }
        resumeApplied = true
        // Presque fini (< 10 s de la fin) ou négligeable (< 5 s) → on démarre à 0.
        guard target > 5, target < duration - 10 else { return }
        coordinator.seek(to: target)
        currentTime = target
    }

    /// Sauvegarde de progression VOD, throttlée à ~5 s (sauf `force` : fermeture). N'écrit pas
    /// tant qu'une reprise demandée n'est pas appliquée (sinon on écraserait la position par 0).
    private func reportProgress(force: Bool) {
        guard !request.isLive, let onProgress else { return }
        guard effectiveResume == nil || resumeApplied else { return }
        guard currentTime > 0 else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastProgressReport) >= 5 else { return }
        lastProgressReport = now
        onProgress(Int(currentTime), duration > 0 ? Int(duration) : nil)
    }

    private func fireEndedOnce() {
        guard !request.isLive, !endedFired else { return }
        endedFired = true
        onEnded()
    }

    // MARK: - Bandeau chaîne (Direct) : logo + nom + émission en cours, ~5 s au changement

    private func showChannelBadgeTemporarily() {
        withAnimation { showChannelBadge = true }
        let work = DispatchWorkItem { withAnimation { showChannelBadge = false } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private var channelBadge: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom) {
                HStack(spacing: 10) {
                    if let u = channelLogoURL.flatMap({ URL(string: $0) }), URLGuard.isPlayable(u) {
                        AsyncImage(url: u) { img in img.resizable().scaledToFit() } placeholder: { Color.clear }
                            .frame(width: 40, height: 40)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(request.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                        if let now = nowNext?.now, !now.isEmpty {
                            Text(now).font(.caption).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                        }
                    }
                }
                .padding(10)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                Spacer(minLength: 0)
            }
        }
        .padding()
        .allowsHitTesting(false)
    }
}
