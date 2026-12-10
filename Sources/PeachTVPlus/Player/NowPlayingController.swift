import Foundation
import AVFoundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#endif

/// Session audio de lecture, **partagée** par les deux moteurs (AVPlayer et VLC) : `.playback` +
/// `.moviePlayback` → son qui continue écran verrouillé / en arrière-plan (mode `audio` de
/// `project.yml`), routage AirPlay propre. Posée par `PlaybackCoordinator` avant chaque démarrage de
/// moteur (idempotent) ; relâchée à la fermeture du lecteur.
enum PlaybackAudioSession {
    static func activate() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    /// À appeler APRÈS l'arrêt du moteur (sinon `setActive(false)` échoue silencieusement).
    static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// **Seul propriétaire** de « Lecture en cours » (écran verrouillé / Centre de contrôle) et des
/// commandes à distance (play/pause, saut +10 s / −60 s, scrub). Parité avec le MediaSession Android.
///
/// À utiliser depuis le thread principal (comme `PlaybackCoordinator`) ; les gestionnaires de
/// commandes, appelés par le système sur un thread quelconque, rebondissent sur le main.
/// Aucune URL n'est journalisée ; la pochette vient du cache URL **déjà rempli** (aucun appel réseau).
/// À valider par la CI (build-test) puis sur appareil (écran verrouillé réel).
final class NowPlayingController: ObservableObject {

    /// Saut avant / arrière (secondes) — spec : recul 1 min / avance 10 s.
    static let skipForwardSeconds: Double = 10
    static let skipBackwardSeconds: Double = 60

    private weak var coordinator: PlaybackCoordinator?
    private var title = ""
    private var subtitle: String?
    private var isLive = false
    private var artwork: MPMediaItemArtwork?
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var lastPush = Date.distantPast
    private var lastDuration: Double = 0
    private var active = false

    // MARK: - Cycle de vie

    /// (Re)configure pour un nouveau média. Remplace entièrement l'état précédent (pas de zombie
    /// au changement de chaîne / d'épisode).
    func configure(coordinator: PlaybackCoordinator, title: String, subtitle: String?,
                   isLive: Bool, artworkURL: String?) {
        removeCommands()
        self.coordinator = coordinator
        self.title = title
        self.subtitle = subtitle
        self.isLive = isLive
        self.artwork = Self.cachedArtwork(artworkURL)
        self.lastDuration = 0
        self.active = true
        installCommands()
        push(force: true)
    }

    /// Met à jour sous-titre (émission en cours en Direct) sans tout reconfigurer.
    func updateSubtitle(_ newSubtitle: String?) {
        guard active, newSubtitle != subtitle else { return }
        subtitle = newSubtitle
        push(force: true)
    }

    /// Appelé à chaque changement d'état du coordinateur, après un seek, et par le ticker.
    /// `force` = changement d'état / seek ; sinon repoussé au plus toutes les 10 s (le système
    /// extrapole le temps écoulé à partir du taux de lecture).
    func refresh(force: Bool) {
        guard active else { return }
        if !force {
            let d = coordinator?.durationSeconds ?? 0
            if lastDuration == 0, d > 0 { push(force: true); return }   // durée enfin connue
        }
        push(force: force)
    }

    /// Fermeture du lecteur : efface les infos, retire les commandes, relâche la session audio.
    /// À appeler après `coordinator.stop()`.
    func tearDown() {
        active = false
        removeCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        coordinator = nil
        PlaybackAudioSession.deactivate()
    }

    // MARK: - Infos

    private func push(force: Bool, elapsedOverride: Double? = nil) {
        guard active else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastPush) >= 10 else { return }
        lastPush = now

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: isLive,
        ]
        if let subtitle, !subtitle.isEmpty { info[MPMediaItemPropertyArtist] = subtitle }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }

        let playing = coordinator?.state == .playing
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        if !isLive {
            if let d = coordinator?.durationSeconds, d > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = d
                lastDuration = d
            }
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsedOverride ?? coordinator?.currentTimeSeconds ?? 0
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Pochette depuis le cache URL déjà rempli (logo/poster affiché dans l'UI) — jamais de requête.
    private static func cachedArtwork(_ urlString: String?) -> MPMediaItemArtwork? {
        #if canImport(UIKit)
        guard let s = urlString, let url = URL(string: s), URLGuard.isPlayable(url),
              let cached = URLCache.shared.cachedResponse(for: URLRequest(url: url)),
              let image = UIImage(data: cached.data) else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        #else
        return nil
        #endif
    }

    // MARK: - Commandes à distance

    private func installCommands() {
        let center = MPRemoteCommandCenter.shared()

        add(center.playCommand) { $0.coordinator?.resume() }
        add(center.pauseCommand) { $0.coordinator?.pause() }
        add(center.togglePlayPauseCommand) { me in
            guard let c = me.coordinator else { return }
            if c.state == .playing { c.pause() } else { c.resume() }
        }

        let vod = !isLive
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipForwardSeconds)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipBackwardSeconds)]
        let scrubbable: [MPRemoteCommand] = [center.skipForwardCommand, center.skipBackwardCommand,
                                              center.changePlaybackPositionCommand]
        for command in scrubbable {
            command.isEnabled = vod
        }
        // Direct : pas de saut ni de scrub (évite aussi les boutons grisés trompeurs).
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false

        guard vod else { return }
        add(center.skipForwardCommand) { $0.skip(by: Self.skipForwardSeconds) }
        add(center.skipBackwardCommand) { $0.skip(by: -Self.skipBackwardSeconds) }
        let scrub = center.changePlaybackPositionCommand
        let token = scrub.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let position = e.positionTime
            DispatchQueue.main.async { self.seek(to: position) }
            return .success
        }
        commandTokens.append((scrub, token))
    }

    private func add(_ command: MPRemoteCommand, _ action: @escaping (NowPlayingController) -> Void) {
        command.isEnabled = true
        let token = command.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            DispatchQueue.main.async { action(self) }
            return .success
        }
        commandTokens.append((command, token))
    }

    private func removeCommands() {
        for (command, token) in commandTokens { command.removeTarget(token) }
        commandTokens.removeAll()
        let center = MPRemoteCommandCenter.shared()
        let all: [MPRemoteCommand] = [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
                                        center.skipForwardCommand, center.skipBackwardCommand,
                                        center.changePlaybackPositionCommand]
        for command in all {
            command.isEnabled = false
        }
    }

    private func skip(by delta: Double) {
        guard let c = coordinator, let t = c.currentTimeSeconds else { return }
        seek(to: t + delta)
    }

    private func seek(to seconds: Double) {
        guard !isLive, let c = coordinator else { return }
        var target = max(0, seconds)
        if let d = c.durationSeconds, d > 0 { target = min(target, max(0, d - 1)) }
        c.seek(to: target)
        push(force: true, elapsedOverride: target)   // le moteur n'a pas encore rapporté la nouvelle position
    }
}
