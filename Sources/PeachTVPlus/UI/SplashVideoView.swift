import SwiftUI
import UIKit
import AVFoundation

/// Écran de démarrage **vidéo** : joue l'animation d'ouverture (`ouverture_peachtv.mp4`) en
/// accéléré **×1.5** (comme l'Android), puis appelle `onFinish`. Replis : si la vidéo manque ou
/// échoue → logo fixe + fin immédiate ; filet de sécurité 10 s pour ne jamais rester bloqué.
///
/// Robustesse iPad : la lecture est portée par un contrôleur (`SplashController`, `@StateObject`)
/// dont `start` est **idempotent** (un seul `AVPlayer`, une seule lecture même si `onAppear`
/// est rappelé), et la couche vidéo est **épinglée** aux `bounds` plein écran (pas de saut
/// « petite puis grande » lors des passes de mise en page de l'iPad).
struct SplashVideoView: View {
    var onFinish: () -> Void

    @StateObject private var controller = SplashController()

    var body: some View {
        ZStack {
            // Fond noir plein écran, indépendant de la vidéo : la bande 9:16 est centrée dessus.
            Theme.background
            if let player = controller.player {
                PlayerLayerView(player: player)
            } else {
                Image("Logo").resizable().scaledToFit().frame(width: 180, height: 180)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear { controller.start(onFinish: onFinish) }
    }
}

/// Pilote le splash : un seul player, une seule fin. Isolé sur le main actor.
@MainActor
final class SplashController: ObservableObject {
    @Published private(set) var player: AVPlayer?

    private var started = false
    private var finished = false
    private var onFinish: (() -> Void)?
    private var endObserver: NSObjectProtocol?
    private var watchdog: Task<Void, Never>?

    func start(onFinish: @escaping () -> Void) {
        guard !started else { return }   // idempotent : jamais de 2e player ni de 2e lecture
        started = true
        self.onFinish = onFinish

        guard let url = Bundle.main.url(forResource: "ouverture_peachtv", withExtension: "mp4") else {
            finish(); return   // pas de vidéo → logo + fin immédiate
        }
        // Son autorisé pendant le splash (catégorie lecture), best-effort.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        player = p

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.finish() }
        }

        p.play()
        p.rate = 1.5   // ×1.5 (après play, sinon la lecture repart à 1.0)

        // Filet de sécurité : on ne reste jamais coincé sur le splash.
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        watchdog?.cancel()
        watchdog = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        let done = onFinish
        onFinish = nil
        done?()
    }
}

/// Couche vidéo nue (sans contrôles système), contrairement à `VideoPlayer` d'AVKit.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.backgroundColor = .clear
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect   // bande 9:16 centrée, jamais rognée
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player { uiView.playerLayer.player = player }
    }
}

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Épingle la couche aux bounds courants, sans animation implicite (évite le
        // « petit → grand » visible quand l'iPad enchaîne plusieurs passes de mise en page).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
