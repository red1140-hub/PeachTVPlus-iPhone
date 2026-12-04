import Foundation

/// Identifiant client Plex (`X-Plex-Client-Identifier`) : UUID **stable**, généré une fois puis
/// persisté. Valeur **non sensible** (simple nom d'appareil pour le serveur) — seule donnée Plex
/// autorisée hors Keychain ; jamais de jeton ici.
enum PlexClientIdentifier {
    static let storageKey = "plex.clientIdentifier"

    /// Valeur de l'appareil (initialisée une seule fois, thread-safe : `static let` paresseux).
    private static let cached: String = resolve(in: .standard)

    static var current: String { cached }

    /// Lit l'identifiant stocké ou en crée un. Injectable pour les tests.
    static func resolve(in defaults: UserDefaults) -> String {
        if let existing = defaults.string(forKey: storageKey), !existing.isEmpty {
            return existing
        }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: storageKey)
        return fresh
    }
}

/// `PlexItem` + URL lisible → `PlaybackRequest` (VOD, reprise à la position serveur).
enum PlexPlaybackURLBuilder {
    /// `url` est éphémère (jeton en query) : elle n'est jamais persistée ni journalisée.
    static func request(for item: PlexItem, url: URL) -> PlaybackRequest {
        PlaybackRequest(url: url,
                        title: item.title,
                        isLive: false,
                        startSeconds: resumeSeconds(for: item))
    }

    /// Position de reprise en secondes ; `nil` si rien à reprendre (0, absent, ou au-delà de la durée).
    static func resumeSeconds(for item: PlexItem) -> Double? {
        guard let offset = item.viewOffsetMs, offset > 0 else { return nil }
        if let duration = item.durationMs, duration > 0, offset >= duration { return nil }
        return Double(offset) / 1000
    }
}

/// Choix du moteur en direct play. AVPlayer ne lit que mp4/m4v/mov ; MKV/HEVC/TS/AVI/etc. exigent
/// VLC. Si VLC est absent (repli factice, ex. simulateur), l'appelant affiche `unsupportedMessage`
/// au lieu de lancer une lecture silencieusement cassée (Review Focus #4).
enum PlexEngineChoice {
    private static let avPlayerExts: Set<String> = ["mp4", "m4v", "mov"]

    /// `true` si l'app est liée à VLCKit (build device). Le simulateur compile le repli factice.
    static var vlcAvailable: Bool {
        #if canImport(VLCKitSPM)
        return true
        #else
        return false
        #endif
    }

    static func needsVLC(ext: String?) -> Bool {
        !avPlayerExts.contains(normalized(ext))
    }

    /// Moteur préféré. Sans VLC, on retombe sur AVPlayer (meilleur effort) — l'appelant doit alors
    /// consulter `unsupportedMessage(ext:)` avant de lancer.
    static func preferred(for ext: String?, vlcAvailable: Bool) -> PlaybackEngineKind {
        guard needsVLC(ext: ext) else { return .avPlayer }
        return vlcAvailable ? .vlc : .avPlayer
    }

    /// Message FR à afficher **si le conteneur exige VLC** (à utiliser quand `vlcAvailable == false`).
    /// `nil` si AVPlayer sait lire ce format.
    static func unsupportedMessage(ext: String?) -> String? {
        guard needsVLC(ext: ext) else { return nil }
        let label = normalized(ext).isEmpty ? "Ce format" : "Le format \(normalized(ext).uppercased())"
        return "\(label) n'est pas pris en charge par le lecteur natif et le lecteur VLC est indisponible sur cet appareil."
    }

    /// Raccourci : message à afficher, ou `nil` si la lecture peut être lancée.
    static func playbackIssue(ext: String?, vlcAvailable: Bool) -> String? {
        vlcAvailable ? nil : unsupportedMessage(ext: ext)
    }

    private static func normalized(_ ext: String?) -> String {
        (ext ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}

/// Écrit la progression de lecture vers `/:/timeline` (write-back Plex). `.playing` est limité à
/// un envoi par `minInterval` et par élément ; `.paused`/`.stopped` partent toujours immédiatement
/// (position finale fiable). Meilleur effort : une panne n'interrompt jamais la lecture.
actor PlexProgressReporter {
    private let api: PlexAPIProtocol
    private let minInterval: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private var lastSent: (ratingKey: String, at: TimeInterval)?

    init(api: PlexAPIProtocol,
         minInterval: TimeInterval = 10,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.api = api
        self.minInterval = minInterval
        self.now = now
    }

    func report(ratingKey: String, timeMs: Int, durationMs: Int, state: PlexPlaybackState) async {
        let t = now()
        if state == .playing, let last = lastSent, last.ratingKey == ratingKey, t - last.at < minInterval {
            return
        }
        lastSent = (ratingKey, t)
        await api.postTimeline(ratingKey: ratingKey, timeMs: timeMs, state: state, durationMs: durationMs)
    }
}
