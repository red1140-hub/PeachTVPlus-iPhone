import Foundation

/// Erreurs de chargement d'image Plex. Aucune ne porte d'URL (le jeton est en query).
enum PlexImageError: Error, Equatable {
    case unsupportedScheme
    case invalidResponse
    case http(Int)
    case empty
    case tooLarge
}

/// Garde de redirection : refuse un downgrade HTTPS→HTTP ou un changement d'hôte/port (le jeton en
/// query ne doit pas suivre une redirection vers un autre serveur ni passer en clair).
final class PlexRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Pure, testable.
    static func allows(from: URL?, to: URL?) -> Bool {
        guard let from, let to,
              let fromScheme = from.scheme?.lowercased(), let toScheme = to.scheme?.lowercased(),
              toScheme == "http" || toScheme == "https" else { return false }
        if fromScheme == "https", toScheme == "http" { return false }
        guard let fromHost = from.host?.lowercased(), let toHost = to.host?.lowercased(),
              fromHost == toHost, from.port == to.port else { return false }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.allows(from: task.originalRequest?.url, to: request.url) ? request : nil)
    }
}

/// Chargeur d'images Plex **sans cache disque** : les URLs d'images portent `X-Plex-Token` en
/// query, elles ne doivent jamais être écrites dans l'`URLCache` partagé (`URLSession.shared`).
/// Par défaut la session est `PlexSession.uncached` (éphémère, `urlCache = nil`).
/// **Ne journalise rien** (ni URL, ni erreur détaillée) et n'écrit rien sur disque.
struct PlexImageLoader: Sendable {
    /// Plafond défensif : le contenu serveur est une donnée hostile.
    static let maxBytes = 20 * 1024 * 1024

    let session: URLSession
    /// Consentement HTTP par hôte : l'URL porte `X-Plex-Token`, donc en clair (http) seulement si
    /// consenti pour ce serveur (`NSAllowsArbitraryLoads` actif ⇒ seule barrière). Lu à chaque requête
    /// (révocation immédiate) ; l'instance partagée lit le même `UserDefaults` que `AppContainer`.
    let consent: CleartextConsent

    static let shared = PlexImageLoader()

    init(session: URLSession = PlexSession.uncached, consent: CleartextConsent = CleartextConsent()) {
        self.session = session
        self.consent = consent
    }

    /// Télécharge les octets d'une image. Lève `PlexImageError` / `URLError` (annulation incluse).
    func data(from url: URL) async throws -> Data {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              consent.maySendCredentials(to: url) else {
            throw PlexImageError.unsupportedScheme
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request, delegate: PlexRedirectGuard())
        guard let http = response as? HTTPURLResponse else { throw PlexImageError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw PlexImageError.http(http.statusCode) }
        guard !data.isEmpty else { throw PlexImageError.empty }
        guard data.count <= Self.maxBytes else { throw PlexImageError.tooLarge }
        return data
    }
}
