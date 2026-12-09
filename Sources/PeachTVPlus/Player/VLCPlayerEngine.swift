import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(VLCKitSPM)
import VLCKitSPM
#endif

// Moteur VLC (MobileVLCKit empaqueté en « VLCKitSPM », M3b) : lit le MPEG-TS brut, HEVC,
// AC3/DTS qu'AVPlayer refuse. Conforme au même `VideoEngine` que `AVPlayerEngine` → le
// coordinateur bascule de l'un à l'autre sans rien connaître de l'implémentation.
//
// ⚠️ Non testé en CI (nécessite un flux réel + une sortie vidéo). La logique de bascule et de
// retry est, elle, testée via `PlaybackCoordinator` avec des moteurs factices.

#if canImport(VLCKitSPM)

final class VLCPlayerEngine: NSObject, VideoEngine {

    let kind: PlaybackEngineKind = .vlc

    private(set) var state: PlaybackState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((PlaybackState) -> Void)?

    private let player = VLCMediaPlayer()
    private var isLive = false

    override init() {
        super.init()
        player.delegate = self
    }

    func prepare(url: URL, profile: BufferProfile, isLive: Bool) {
        self.isLive = isLive
        setState(.preparing)
        let media = VLCMedia(url: url)
        // `--network-caching` en option **par média** (préfixe « : ») — module le buffer VLC
        // selon le profil choisi (faible latence ↔ anti-saccade). Voir `BufferProfile`.
        media.addOption(":network-caching=\(profile.vlcNetworkCachingMs)")
        player.media = media
    }

    func play() { player.play() }

    func pause() {
        if player.canPause { player.pause() }
        setState(.paused)
    }

    func stop() {
        player.stop()
        setState(.idle)
    }

    func seek(to seconds: Double) {
        guard !isLive, player.isSeekable else { return }   // pas de scrub libre en direct
        player.time = VLCTime(int: Int32(seconds * 1000))
    }

    var currentTimeSeconds: Double? {
        let ms = player.time.intValue              // VLCTime non-optionnel ; ms, 0 si indisponible
        return ms > 0 ? Double(ms) / 1000 : nil
    }

    var durationSeconds: Double? {
        let ms = player.media?.length.intValue ?? 0
        return ms > 0 ? Double(ms) / 1000 : nil
    }

    // Pistes audio / sous-titres : sélection non branchée pour VLC (l'API de pistes de la
    // version VLCKitSPM embarquée reste à confirmer sur Mac). On garde l'implémentation par
    // défaut du protocole (pistes vides) → le build ne dépend d'aucun symbole VLCKit incertain.
    // L'AVPlayer, lui, expose bien ses pistes (voir `AVPlayerEngine`). À rebrancher plus tard.

    // MARK: - Format d'image (meilleur effort — À VALIDER EN RECETTE APPAREIL)
    //
    // On n'utilise QUE `scaleFactor` (float, 0 = ajuster à la vue) et `videoSize` : aucune propriété
    // `char *` (`videoAspectRatio` / `videoCropGeometry`) dont la signature Swift n'est pas vérifiée.
    //  - Ajusté : scaleFactor = 0 (VLC ajuste l'image entière à la vue).
    //  - Zoom   : scaleFactor = échelle « couvrir » (max des rapports vue/vidéo, en pixels).
    //  - Rempli : approximé par « couvrir » aussi (l'étirement exact exige `videoAspectRatio`,
    //             à brancher une fois l'en-tête VLCKit 3.6 vérifié sur Mac).
    // `videoSize` n'est connu qu'une fois la vidéo décodée → le mode est ré-appliqué aux
    // changements d'état du lecteur. Une rotation d'écran n'est reprise qu'au prochain changement d'état.

    private var resizeMode: PlayerResizeMode = .fit

    func setResizeMode(_ mode: PlayerResizeMode) {
        resizeMode = mode
        applyResizeMode()
    }

    private func applyResizeMode() {
        #if canImport(UIKit)
        switch resizeMode {
        case .fit:
            player.scaleFactor = 0
        case .zoom, .fill:
            let video = player.videoSize
            guard video.width > 0, video.height > 0,
                  let view = drawableView, view.bounds.width > 0, view.bounds.height > 0 else {
                return   // taille pas encore connue : réessai au prochain changement d'état
            }
            let screenScale = view.window?.screen.scale ?? view.traitCollection.displayScale
            let px = max(screenScale, 1)
            let cover = max(view.bounds.width * px / video.width,
                            view.bounds.height * px / video.height)
            player.scaleFactor = Float(cover)
        }
        #endif
    }

    #if canImport(UIKit)
    private weak var drawableView: UIView?

    func attach(to view: UIView) {
        drawableView = view
        player.drawable = view
    }
    #endif

    private func setState(_ new: PlaybackState) {
        state = new
        if new == .playing { applyResizeMode() }   // `videoSize` devient disponible
    }
}

extension VLCPlayerEngine: VLCMediaPlayerDelegate {

    @objc func mediaPlayerStateChanged(_ aNotification: Notification) {
        let mapped: PlaybackState
        switch player.state {
        case .opening:    mapped = .preparing
        case .buffering:  mapped = player.isPlaying ? .playing : .buffering
        case .playing:    mapped = .playing
        case .paused:     mapped = .paused
        case .stopped:    mapped = .idle
        case .ended:      mapped = .ended
        case .error:      mapped = .failed(.unsupported)  // conteneur/codec illisible → bascule
        case .esAdded:    mapped = state                  // pistes détectées : pas d'état visible
        @unknown default: mapped = state
        }
        // VLCKit notifie sur le thread principal ; on reste défensif par cohérence avec AVPlayerEngine.
        if Thread.isMainThread {
            setState(mapped)
        } else {
            DispatchQueue.main.async { [weak self] in self?.setState(mapped) }
        }
    }
}

#else

/// Repli : `VLCKitSPM` n'a pas pu être résolu/importé. Moteur-fantôme qui échoue aussitôt
/// pour que le coordinateur bascule vers AVPlayer — l'app reste liable et fonctionnelle
/// (sans lecture TS brut) même si la résolution SPM de VLCKit casse en CI.
final class VLCPlayerEngine: VideoEngine {

    let kind: PlaybackEngineKind = .vlc

    private(set) var state: PlaybackState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    var onStateChange: ((PlaybackState) -> Void)?

    func prepare(url: URL, profile: BufferProfile, isLive: Bool) {
        state = .failed(.unsupported)
    }

    func play() {}
    func pause() {}
    func stop() { state = .idle }
    func seek(to seconds: Double) {}

    var currentTimeSeconds: Double? { nil }
    var durationSeconds: Double? { nil }

    #if canImport(UIKit)
    func attach(to view: UIView) {}
    #endif
}

#endif
