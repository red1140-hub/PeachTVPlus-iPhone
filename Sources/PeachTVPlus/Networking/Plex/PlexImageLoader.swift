import Foundation

/// Erreurs de chargement d'image Plex. Aucune ne porte d'URL (le jeton est en query).
enum PlexImageError: Error, Equatable {
    case unsupportedScheme
    case invalidResponse
    case http(Int)
    case empty
    case tooLarge
}

/// Chargeur d'images Plex **sans cache disque** : les URLs d'images portent `X-Plex-Token` en
/// query, elles ne doivent jamais être écrites dans l'`URLCache` partagé (`URLSession.shared`).
/// Par défaut la session est `PlexSession.uncached` (éphémère, `urlCache = nil`).
/// **Ne journalise rien** (ni URL, ni erreur détaillée) et n'écrit rien sur disque.
struct PlexImageLoader: Sendable {
    /// Plafond défensif : le contenu serveur est une donnée hostile.
    static let maxBytes = 20 * 1024 * 1024

    let session: URLSession

    static let shared = PlexImageLoader()

    init(session: URLSession = PlexSession.uncached) {
        self.session = session
    }

    /// Télécharge les octets d'une image. Lève `PlexImageError` / `URLError` (annulation incluse).
    func data(from url: URL) async throws -> Data {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw PlexImageError.unsupportedScheme
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PlexImageError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw PlexImageError.http(http.statusCode) }
        guard !data.isEmpty else { throw PlexImageError.empty }
        guard data.count <= Self.maxBytes else { throw PlexImageError.tooLarge }
        return data
    }
}
