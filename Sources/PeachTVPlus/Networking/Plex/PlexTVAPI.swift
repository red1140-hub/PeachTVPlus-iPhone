import Foundation

/// Serveur découvert via plex.tv + son jeton d'accès (secret : à stocker en Keychain uniquement).
struct PlexDiscoveredServer: Equatable {
    let server: PlexServer
    let accessToken: String
}

/// Découverte **optionnelle** des serveurs d'un compte plex.tv. Séparée de `PlexAPIProtocol`
/// (qui cible UN serveur) pour ne casser aucune signature existante.
protocol PlexAccountDiscovering: Sendable {
    func discoverServers(accountToken: String) async throws -> [PlexDiscoveredServer]
}

/// Client minimal de `https://plex.tv/api/v2/resources`. Le jeton de compte part en **en-tête**
/// (jamais en query) ; aucune URL ni jeton n'est logué ; pas de contournement de certificat.
struct PlexTVAPI: PlexAccountDiscovering {
    let clientId: String
    let session: URLSession

    init(clientId: String, session: URLSession = PlexSession.uncached) {
        self.clientId = clientId
        self.session = session
    }

    /// URL de la requête `resources` (pure, testée). `includeRelay=1` : on mémorise aussi les relais
    /// (repli quand aucune connexion directe n'est joignable) ; le jeton n'est JAMAIS dans l'URL.
    static func resourcesURL() -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "plex.tv"
        components.path = "/api/v2/resources"
        components.queryItems = [URLQueryItem(name: "includeHttps", value: "1"),
                                 URLQueryItem(name: "includeRelay", value: "1")]
        return components.url
    }

    func discoverServers(accountToken: String) async throws -> [PlexDiscoveredServer] {
        guard let url = Self.resourcesURL() else { throw PlexError.invalidResponse }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(accountToken, forHTTPHeaderField: "X-Plex-Token")
        request.setValue(clientId, forHTTPHeaderField: "X-Plex-Client-Identifier")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let code = (error as? URLError)?.code.rawValue ?? (error as NSError).code
            RedactingLogger.error("plex.tv transport: échec réseau (code \(code))")
            throw PlexError.transport("erreur réseau")
        }
        guard let http = response as? HTTPURLResponse else { throw PlexError.invalidResponse }
        switch http.statusCode {
        case 200..<300: break
        case 401, 403:  throw PlexError.tokenExpired
        default:
            RedactingLogger.error("plex.tv: statut HTTP \(http.statusCode)")
            throw PlexError.http(http.statusCode)
        }
        guard !data.isEmpty else { return [] }
        let dto: ResourcesDTO
        do {
            dto = try JSONDecoder().decode(ResourcesDTO.self, from: data)
        } catch {
            RedactingLogger.error("plex.tv: décodage échoué")
            throw PlexError.decoding(String(describing: type(of: error)))
        }
        return Self.discovered(dto)
    }

    /// Pur (testable) : ressources → serveurs + jeton d'accès PROPRE. Un serveur sans `accessToken`
    /// est ignoré : le jeton de compte (privilège large) n'est jamais prêté à un serveur.
    static func discovered(_ dto: ResourcesDTO) -> [PlexDiscoveredServer] {
        let tokens = PlexMapping.accessTokens(dto)
        return PlexMapping.servers(dto).compactMap { server in
            tokens[server.id].map { PlexDiscoveredServer(server: server, accessToken: $0) }
        }
    }
}
