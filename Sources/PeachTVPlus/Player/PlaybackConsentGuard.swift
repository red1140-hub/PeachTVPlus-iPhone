import Foundation

/// Recontrôle du **consentement HTTP** au moment de la lecture (suivi audit, résidu BASSE).
///
/// Une URL Plex `http` porte `X-Plex-Token` en query : si l'utilisateur révoque le consentement après
/// la construction de l'URL, le moteur continuerait de l'envoyer en clair. Le coordinateur appelle ce
/// garde à chaque (re)démarrage de moteur et périodiquement pendant la lecture. Ne s'applique **qu'aux
/// URL `http` à jeton Plex** : HTTPS, Xtream, fichiers locaux ne sont jamais touchés.
enum PlaybackConsentGuard {

    /// `true` si l'URL est en `http` ET porte `X-Plex-Token` en query.
    static func carriesPlexToken(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return false }
        return items.contains {
            $0.name.caseInsensitiveCompare(PlexURLBuilder.tokenParameter) == .orderedSame
        }
    }

    /// Erreur à afficher si la lecture doit être refusée ; `nil` = autorisée (ou pas de contrôle).
    static func blockingError(for url: URL, consent: CleartextConsent?) -> PlaybackError? {
        guard let consent, carriesPlexToken(url), !consent.maySendCredentials(to: url) else { return nil }
        return .cleartextRevoked
    }
}
