import Foundation

/// Erreurs typées de la couche Plex. 401 → `.tokenExpired` (jeton expiré/invalide en cours
/// de navigation : l'UI affiche un bandeau + action « Corriger », jamais un écran muet).
/// 402/403/451 d'un **serveur** → `.accessDenied` (pas d'abonnement Plex, bibliothèque non autorisée…) :
/// corriger le jeton n'y changerait rien, donc **aucune** action « Corriger » (message + « Réessayer »).
enum PlexError: Error, Equatable {
    case invalidResponse
    case http(Int)
    case tokenExpired
    case accessDenied(Int)
    case transport(String)
    case decoding(String)
}

extension PlexError {
    /// Classe un statut HTTP d'erreur renvoyé par un **serveur** Plex (pur, testé).
    /// `nil` = ni 401 ni refus d'accès : le code appelant décide (`.http`).
    static func fromServerStatus(_ code: Int) -> PlexError? {
        switch code {
        case 401:           return .tokenExpired
        case 402, 403, 451: return .accessDenied(code)
        default:            return nil
        }
    }

    /// Message court en français, **sûr à afficher** (aucun jeton, aucune URL).
    var frenchMessage: String {
        switch self {
        case .tokenExpired:           return "Le jeton Plex est expiré ou invalide. Corrigez-le dans les serveurs."
        case .accessDenied:           return "Accès refusé — cet élément nécessite un abonnement Plex ou n'est pas accessible avec ce compte."
        case .transport(let message): return "Connexion au serveur Plex impossible (\(message))."
        case .http(let code):         return "Erreur du serveur Plex (code \(code))."
        case .invalidResponse:        return "Réponse inattendue du serveur Plex."
        case .decoding:               return "Le serveur Plex a renvoyé des données illisibles."
        }
    }
}

/// Accès réseau bas niveau à un serveur Plex (un serveur = une instance).
protocol PlexAPIProtocol: Sendable {
    func hubs() async throws -> MediaContainerDTO
    func librarySections() async throws -> MediaContainerDTO
    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool) async throws -> MediaContainerDTO
    /// Version paginée. Implémentation par défaut (extension) pour les doublures de test : page 0 =
    /// `items(sectionKey:sort:unwatchedOnly:)`, pages suivantes = conteneur vide.
    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool,
               offset: Int, limit: Int) async throws -> MediaContainerDTO
    func metadata(ratingKey: String) async throws -> MediaContainerDTO
    func children(ratingKey: String) async throws -> MediaContainerDTO
    func search(_ q: String) async throws -> MediaContainerDTO
    func actorTitles(sectionKey: String, tagKey: String) async throws -> MediaContainerDTO
    func ping() async -> Bool
    func postTimeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) async
}

extension PlexAPIProtocol {
    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool,
               offset: Int, limit: Int) async throws -> MediaContainerDTO {
        guard offset == 0 else { return MediaContainerDTO() }
        return try await items(sectionKey: sectionKey, sort: sort, unwatchedOnly: unwatchedOnly)
    }
}

/// Session **sans cache** pour Plex / plex.tv : les URLs portent le jeton en query, elles ne
/// doivent jamais finir dans le cache disque de `URLSession.shared`.
enum PlexSession {
    static let uncached: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()
}

struct PlexAPI: PlexAPIProtocol {
    let builder: PlexURLBuilder
    let token: String
    let clientId: String
    let session: URLSession
    let consent: CleartextConsent

    init(builder: PlexURLBuilder, token: String, clientId: String,
         session: URLSession = PlexSession.uncached,
         consent: CleartextConsent = CleartextConsent()) {
        self.builder = builder
        self.token = token
        self.clientId = clientId
        self.session = session
        self.consent = consent
    }

    func hubs() async throws -> MediaContainerDTO {
        try await get(builder.hubs())
    }

    func librarySections() async throws -> MediaContainerDTO {
        try await get(builder.librarySections())
    }

    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool) async throws -> MediaContainerDTO {
        try await get(builder.items(sectionKey: sectionKey, sort: sort, unwatchedOnly: unwatchedOnly))
    }

    func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool,
               offset: Int, limit: Int) async throws -> MediaContainerDTO {
        try await get(builder.items(sectionKey: sectionKey, sort: sort, unwatchedOnly: unwatchedOnly,
                                    offset: offset, limit: limit))
    }

    func metadata(ratingKey: String) async throws -> MediaContainerDTO {
        try await get(builder.metadata(ratingKey: ratingKey))
    }

    func children(ratingKey: String) async throws -> MediaContainerDTO {
        try await get(builder.children(ratingKey: ratingKey))
    }

    func search(_ q: String) async throws -> MediaContainerDTO {
        try await get(builder.search(q))
    }

    func actorTitles(sectionKey: String, tagKey: String) async throws -> MediaContainerDTO {
        try await get(builder.actorTitles(sectionKey: sectionKey, tagKey: tagKey, limit: PlexProvider.actorTitlesPerLibraryCap))
    }

    /// `true` si le serveur répond 2xx sur la liste des bibliothèques (accessibilité + jeton valides).
    func ping() async -> Bool {
        do {
            _ = try await send(builder.librarySections())
            return true
        } catch {
            return false
        }
    }

    /// Write-back de progression (best effort : une panne ne doit jamais gêner la lecture).
    func postTimeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) async {
        do {
            _ = try await send(builder.timeline(ratingKey: ratingKey, timeMs: timeMs,
                                                state: state, durationMs: durationMs))
        } catch {
            RedactingLogger.debug("Plex timeline: envoi échoué")
        }
    }

    // MARK: - Transport

    /// Requête + validation du statut. **N'écrit jamais l'URL** dans un log (jeton en query).
    private func send(_ url: URL) async throws -> Data {
        // Consentement HTTP respecté à l'ENVOI (une révocation prend effet immédiatement).
        guard consent.maySendCredentials(to: url) else {
            throw PlexError.transport("connexion non chiffrée non autorisée")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
        request.setValue(clientId, forHTTPHeaderField: "X-Plex-Client-Identifier")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            let code = (error as? URLError)?.code.rawValue ?? (error as NSError).code
            RedactingLogger.error("Plex transport: échec réseau (code \(code))")
            throw PlexError.transport(Self.shortReason(error))
        }

        guard let http = response as? HTTPURLResponse else { throw PlexError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        default:
            RedactingLogger.error("Plex: statut HTTP \(http.statusCode)")
            // 401 → jeton expiré ; 402/403/451 → accès refusé (≠ jeton) ; reste → erreur HTTP.
            throw PlexError.fromServerStatus(http.statusCode) ?? PlexError.http(http.statusCode)
        }
    }

    private func get(_ url: URL) async throws -> MediaContainerDTO {
        let data = try await send(url)
        guard !data.isEmpty else { return MediaContainerDTO() }   // vide → état « vide », pas de crash
        do {
            return try JSONDecoder().decode(MediaContainerDTO.self, from: data)
        } catch {
            RedactingLogger.error("Plex: décodage échoué")
            throw PlexError.decoding(String(describing: type(of: error)))
        }
    }

    /// Raison courte et sans URL (le `localizedDescription` d'un `URLError` peut en citer une).
    private static func shortReason(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return "erreur réseau" }
        switch urlError.code {
        case .timedOut:                                  return "délai dépassé"
        case .notConnectedToInternet:                    return "hors connexion"
        case .cannotFindHost, .dnsLookupFailed:          return "serveur introuvable"
        case .cannotConnectToHost:                       return "connexion refusée"
        case .secureConnectionFailed,
             .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:              return "certificat non valide"
        case .appTransportSecurityRequiresSecureConnection: return "connexion HTTP non autorisée"
        default:                                         return "erreur réseau"
        }
    }
}
