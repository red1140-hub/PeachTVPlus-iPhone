import Foundation

// Liaison de compte par PIN (flux officiel `plex.tv/link`, lot D5).
//
// 1. `POST /api/v2/pins` → `{ id, code }` (code court de 4 caractères, saisi sur plex.tv/link).
// 2. L'utilisateur saisit le code sur plex.tv/link.
// 3. On sonde `GET /api/v2/pins/{id}` jusqu'à `authToken` non nul → jeton de COMPTE.
//
// Sécurité : identité client en EN-TÊTES (jamais en query) ; `authToken` = secret, jamais logué, jamais
// dans un état publié ni dans une URL ; erreurs = codes HTTP / types seulement ; aucun contournement ATS.

/// PIN renvoyé par plex.tv. `code` n'est pas un secret durable (expire ~30 min, inutilisable sans l'id).
struct PlexLinkPin: Equatable, Sendable {
    let id: Int
    let code: String
}

enum PlexLinkError: Error, Equatable {
    /// PIN expiré / inconnu (404) : il faut en redemander un.
    case expired
    /// Délai d'attente local dépassé sans liaison.
    case timedOut
    /// Pas de réseau / plex.tv injoignable.
    case network
    case invalidResponse
    case http(Int)

    /// Message FR sûr (aucune donnée sensible).
    var frenchMessage: String {
        switch self {
        case .expired:         return "Le code a expiré. Demande un nouveau code."
        case .timedOut:        return "Le code n'a pas été saisi à temps. Demande un nouveau code."
        case .network:         return "plex.tv est injoignable. Vérifie ta connexion Internet puis réessaie."
        case .invalidResponse: return "Réponse inattendue de plex.tv. Réessaie plus tard."
        case .http(let code):  return "plex.tv a répondu une erreur (code \(code)). Réessaie plus tard."
        }
    }
}

/// Client de liaison (injectable : les tests n'ouvrent jamais de réseau).
protocol PlexLinkClient: Sendable {
    func createPin() async throws -> PlexLinkPin
    /// `nil` tant que l'utilisateur n'a pas saisi le code ; sinon le jeton de compte (secret).
    func checkPin(id: Int) async throws -> String?
}

struct PlexLinkAPI: PlexLinkClient {
    /// Page où l'utilisateur saisit le code.
    static let linkPageURL = URL(string: "https://plex.tv/link")!

    let clientId: String
    let session: URLSession
    let version: String

    init(clientId: String = PlexClientIdentifier.current,
         session: URLSession = PlexSession.uncached,
         version: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0") {
        self.clientId = clientId
        self.session = session
        self.version = version
    }

    // MARK: URLs / requêtes (pures, testées)

    /// Pas de `strong=true` : un PIN « strong » donne un long code destiné à `app.plex.tv/auth`, PAS
    /// saisissable sur plex.tv/link (4 caractères).
    static func createPinURL() -> URL? { URL(string: "https://plex.tv/api/v2/pins") }

    static func checkPinURL(id: Int) -> URL? { URL(string: "https://plex.tv/api/v2/pins/\(id)") }

    /// En-têtes d'identité (pur). Aucun jeton ici.
    func headers() -> [String: String] {
        ["Accept": "application/json",
         "X-Plex-Product": "PeachTV+",
         "X-Plex-Version": version,
         "X-Plex-Client-Identifier": clientId,
         "X-Plex-Platform": "iOS",
         "X-Plex-Device-Name": "PeachTV+"]
    }

    func makeRequest(url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        for (name, value) in headers() { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    // MARK: Décodage (pur, tolérant)

    private struct PinDTO: Decodable {
        let id: Int?
        let code: String?
        let authToken: String?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            id = try? c.decode(Int.self, forKey: .id)
            code = try? c.decode(String.self, forKey: .code)
            authToken = try? c.decode(String.self, forKey: .authToken)   // null / absent → nil
        }
        enum Keys: String, CodingKey { case id, code, authToken }
    }

    static func parsePin(_ data: Data) -> PlexLinkPin? {
        guard let dto = try? JSONDecoder().decode(PinDTO.self, from: data),
              let id = dto.id, let code = dto.code, !code.isEmpty,
              code.count <= 64 else { return nil }
        return PlexLinkPin(id: id, code: code)
    }

    /// Jeton si présent et non vide, sinon `nil`.
    static func parseAuthToken(_ data: Data) -> String? {
        guard let dto = try? JSONDecoder().decode(PinDTO.self, from: data),
              let token = dto.authToken, !token.isEmpty else { return nil }
        return token
    }

    // MARK: Réseau

    func createPin() async throws -> PlexLinkPin {
        guard let url = Self.createPinURL() else { throw PlexLinkError.invalidResponse }
        let data = try await send(makeRequest(url: url, method: "POST"))
        guard let pin = Self.parsePin(data) else { throw PlexLinkError.invalidResponse }
        return pin
    }

    func checkPin(id: Int) async throws -> String? {
        guard let url = Self.checkPinURL(id: id) else { throw PlexLinkError.invalidResponse }
        let data = try await send(makeRequest(url: url, method: "GET"))
        return Self.parseAuthToken(data)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            RedactingLogger.error("plex.tv link: échec réseau (code \((error as NSError).code))")
            throw PlexLinkError.network
        }
        guard let http = response as? HTTPURLResponse else { throw PlexLinkError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 404:       throw PlexLinkError.expired      // PIN expiré ou inconnu
        default:
            RedactingLogger.error("plex.tv link: statut HTTP \(http.statusCode)")
            throw PlexLinkError.http(http.statusCode)
        }
    }
}

/// Sondage du PIN (logique pure : horloge et attente injectées → tests sans réseau ni temps réel).
enum PlexLinkPoller {
    static let defaultInterval: Duration = .seconds(1)
    static let defaultTimeout: Duration = .seconds(300)
    /// Échecs réseau consécutifs tolérés avant d'abandonner (un raté ponctuel ne casse pas la liaison).
    static let maxConsecutiveNetworkFailures = 3

    /// Retourne le jeton de compte. Lève `PlexLinkError.timedOut` / `.expired` / `.network`, ou
    /// `CancellationError` si la tâche est annulée (aucune requête n'est alors émise).
    static func poll(client: PlexLinkClient,
                     pinId: Int,
                     interval: Duration = defaultInterval,
                     timeout: Duration = defaultTimeout,
                     sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> String {
        let intervalSeconds = max(interval.components.seconds, 1)
        let maxAttempts = max(Int(timeout.components.seconds / intervalSeconds), 1)
        var networkFailures = 0
        for _ in 0..<maxAttempts {
            try Task.checkCancellation()
            do {
                if let token = try await client.checkPin(id: pinId) { return token }
                networkFailures = 0
            } catch PlexLinkError.network {
                networkFailures += 1
                if networkFailures >= maxConsecutiveNetworkFailures { throw PlexLinkError.network }
            }
            try Task.checkCancellation()
            try await sleep(interval)
        }
        throw PlexLinkError.timedOut
    }
}
