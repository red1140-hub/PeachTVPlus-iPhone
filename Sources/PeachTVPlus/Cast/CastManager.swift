import Foundation
import Combine

#if canImport(GoogleCast)
import GoogleCast

/// Initialisation unique du contexte Cast (à appeler depuis `AppDelegate.didFinishLaunching`).
/// Récepteur = **Default Media Receiver** (lit HLS/mp4, aucun récepteur à héberger).
enum CastBootstrap {
    static func configure() {
        if GCKCastContext.isSharedInstanceInitialized() { return }
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        // Découverte réseau local seulement après le 1er appui sur le bouton Cast (pas de
        // demande de permission « réseau local » au lancement).
        options.startDiscoveryAfterFirstTapOnCastButton = true
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        GCKCastContext.setSharedInstanceWith(options)
    }
}

/// Centralise Google Cast : état de session, nom de l'appareil, lecture/pause/arrêt, chargement
/// du média courant. Version **réelle** (branche `#if canImport(GoogleCast)`) ; un repli neutre
/// existe dans le `#else`. Les deux branches doivent compiler.
@MainActor
final class CastManager: NSObject, ObservableObject {

    static let shared = CastManager()

    @Published private(set) var state: CastState = .disconnected
    @Published private(set) var deviceName: String?
    @Published private(set) var isPlaying = false

    var isAvailable: Bool { state != .unavailable }
    var isConnected: Bool { state == .connected }

    private weak var observedClient: GCKRemoteMediaClient?

    private override init() {
        super.init()
        guard GCKCastContext.isSharedInstanceInitialized() else {
            state = .unavailable
            return
        }
        let manager = GCKCastContext.sharedInstance().sessionManager
        manager.add(self)
        refreshFromCurrentSession()
    }

    // MARK: - Commandes

    func play() { currentClient?.play() }
    func pause() { currentClient?.pause() }

    func togglePlayPause() { if isPlaying { pause() } else { play() } }

    /// Arrête la lecture sur le récepteur en gardant la session ouverte.
    func stopMedia() { currentClient?.stop() }

    /// Coupe la session Cast (le lecteur local reprend côté `PlayerView`).
    func disconnect() {
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        GCKCastContext.sharedInstance().sessionManager.endSessionAndStopCasting(true)
    }

    /// Charge le média courant sur le récepteur. L'URL (identifiants Xtream) n'est JAMAIS logguée.
    func loadCurrentMedia(request: PlaybackRequest, artworkURL: String? = nil) {
        guard let client = currentClient else { return }
        let plan = CastMediaPlan.make(for: request)
        // Allowlist de schéma (http/https + hôte) AVANT tout envoi au récepteur (anti-SSRF local).
        guard URLGuard.isPlayable(plan.url) else { return }

        let metadata = GCKMediaMetadata(metadataType: request.isLive ? .generic : .movie)
        metadata.setString(request.title, forKey: kGCKMetadataKeyTitle)
        if let subtitle = request.subtitle, !subtitle.isEmpty {
            metadata.setString(subtitle, forKey: kGCKMetadataKeySubtitle)
        }
        if let art = artworkURL, let artURL = URL(string: art),
           artURL.scheme == "http" || artURL.scheme == "https" {
            metadata.addImage(GCKImage(url: artURL, width: 480, height: 270))
        }

        let builder = GCKMediaInformationBuilder(contentURL: plan.url)
        builder.streamType = plan.isLive ? .live : .buffered
        builder.contentType = plan.contentType
        builder.metadata = metadata

        let options = GCKMediaLoadOptions()
        options.autoplay = true

        _ = client.loadMedia(builder.build(), with: options)
    }

    // MARK: - Interne

    private var currentClient: GCKRemoteMediaClient? {
        guard GCKCastContext.isSharedInstanceInitialized() else { return nil }
        return GCKCastContext.sharedInstance().sessionManager.currentCastSession?.remoteMediaClient
    }

    private func refreshFromCurrentSession() {
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession
        observedClient?.remove(self)
        observedClient = nil
        if let session {
            deviceName = session.device.friendlyName
            state = .connected
            if let client = session.remoteMediaClient {
                client.add(self)
                observedClient = client
                isPlaying = client.mediaStatus?.playerState == .playing
            }
        } else if state != .connecting {
            deviceName = nil
            state = .disconnected
            isPlaying = false
        }
    }

    private func setConnecting() {
        state = .connecting
    }

    private func setEnded() {
        observedClient?.remove(self)
        observedClient = nil
        deviceName = nil
        isPlaying = false
        state = .disconnected
    }

    private func setPlaying(_ playing: Bool) {
        isPlaying = playing
    }
}

// MARK: - GCKSessionManagerListener (les callbacks GoogleCast arrivent sur le thread principal)

extension CastManager: GCKSessionManagerListener {

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, willStart session: GCKCastSession) {
        Task { @MainActor in self.setConnecting() }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) {
        Task { @MainActor in self.refreshFromCurrentSession() }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didResumeCastSession session: GCKCastSession) {
        Task { @MainActor in self.refreshFromCurrentSession() }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKCastSession, withError error: Error) {
        Task { @MainActor in self.setEnded() }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKCastSession, withError error: Error?) {
        Task { @MainActor in self.setEnded() }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didSuspend session: GCKCastSession, with reason: GCKConnectionSuspendReason) {
        Task { @MainActor in self.setEnded() }
    }
}

// MARK: - GCKRemoteMediaClientListener

extension CastManager: GCKRemoteMediaClientListener {

    nonisolated func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        let playing = mediaStatus?.playerState == .playing
        Task { @MainActor in self.setPlaying(playing) }
    }
}

#else

/// Repli neutre (simulateur / binaire GoogleCast non résolu) : Cast « indisponible », tout est
/// un no-op. Garde le même contrat que la version réelle pour que l'UI compile partout.
enum CastBootstrap {
    static func configure() {}
}

@MainActor
final class CastManager: ObservableObject {

    static let shared = CastManager()

    @Published private(set) var state: CastState = .unavailable
    @Published private(set) var deviceName: String?
    @Published private(set) var isPlaying = false

    var isAvailable: Bool { false }
    var isConnected: Bool { false }

    private init() {}

    func play() {}
    func pause() {}
    func togglePlayPause() {}
    func stopMedia() {}
    func disconnect() {}
    func loadCurrentMedia(request: PlaybackRequest, artworkURL: String? = nil) {}
}

#endif
