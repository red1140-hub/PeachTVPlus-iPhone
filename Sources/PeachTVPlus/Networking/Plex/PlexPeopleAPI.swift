import Foundation

/// Client du service de métadonnées Plex pour les fiches acteur : **hôte tiers** (`discover.provider.plex.tv`).
///
/// Contrat de confidentialité (fiche de portage §3.4, décision utilisateur) :
/// - n'envoie QUE `GET /library/people/<tagKey>` avec `Accept`, `X-Plex-Client-Identifier`, `X-Plex-Token` ;
/// - le jeton est le **jeton de COMPTE** mémorisé par l'utilisateur (opt-in), JAMAIS un jeton de serveur
///   (c'est à l'appelant — `PlexPersonProfileService` — de ne passer que celui-là) ;
/// - ni email, ni nom, ni nom de serveur, ni titre, ni adresse de serveur ;
/// - hôte **codé en dur**, https seulement, `tagKey` validé, redirections refusées, session sans cache,
///   délai total 6 s, réponse ≤ 256 Kio, bio ≤ 4 000 caractères, aucun contournement de certificat.
/// Meilleur effort : tout échec → `nil` (jamais d'erreur affichée). Journal : code seulement.
struct PlexPeopleAPI: Sendable {
    static let host = "discover.provider.plex.tv"
    static let timeout: TimeInterval = 6
    static let maxBytes = 256 * 1024
    static let maxSummaryLength = 4000

    let clientId: String
    let session: URLSession

    init(clientId: String, session: URLSession = PlexSession.uncached) {
        self.clientId = clientId
        self.session = session
    }

    /// `^[A-Za-z0-9_-]{1,64}$` — le `tagKey` vient d'un serveur potentiellement hostile (anti-injection
    /// de chemin / paramètres). Pur, testé.
    static func isValidTagKey(_ key: String) -> Bool {
        guard (1...64).contains(key.utf8.count) else { return false }
        return key.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
        }
    }

    /// URL de la requête (`nil` si `tagKey` invalide). Hôte et schéma constants.
    static func requestURL(tagKey: String) -> URL? {
        guard isValidTagKey(tagKey) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.path = "/library/people/\(tagKey)"
        return c.url
    }

    private enum Failure: Error { case status(Int), tooLarge, invalid, timeout }

    /// Profil de la personne, ou `nil` (jeton vide, `tagKey` invalide, réseau, 4xx/5xx, trop gros, illisible).
    func person(tagKey: String, accountToken: String) async -> PlexPersonProfile? {
        guard !accountToken.isEmpty, let url = Self.requestURL(tagKey: tagKey) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(clientId, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue(accountToken, forHTTPHeaderField: "X-Plex-Token")

        do {
            let data = try await withDeadline(seconds: Self.timeout) { try await self.download(request) }
            return Self.profile(from: data)
        } catch is CancellationError {
            return nil
        } catch Failure.status(let code) {
            RedactingLogger.error("Plex: bio acteur indisponible (code \(code))")
            return nil
        } catch {
            RedactingLogger.error("Plex: bio acteur indisponible (réseau ou réponse invalide)")
            return nil
        }
    }

    // MARK: - Réseau

    private func download(_ request: URLRequest) async throws -> Data {
        // Redirections : `PlexRedirectGuard` n'autorise que même hôte + même port + pas de downgrade.
        let (bytes, response) = try await session.bytes(for: request, delegate: PlexRedirectGuard())
        guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
        guard (200..<300).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        if http.expectedContentLength > Int64(Self.maxBytes) { throw Failure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > Self.maxBytes { throw Failure.tooLarge }
        }
        return data
    }

    /// Délai TOTAL (le `timeoutInterval` d'URLSession n'est qu'un délai d'inactivité).
    private func withDeadline<T: Sendable>(seconds: TimeInterval,
                                           _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw Failure.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw Failure.invalid }
            return first
        }
    }

    // MARK: - Décodage / bornes (pur)

    /// Données brutes → profil borné. `nil` si rien d'exploitable.
    static func profile(from data: Data) -> PlexPersonProfile? {
        guard !data.isEmpty, data.count <= maxBytes,
              let env = try? JSONDecoder().decode(PlexPersonEnvelopeDTO.self, from: data),
              let dto = env.person else { return nil }
        let summary = dto.summary.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxSummaryLength)) }
        let profile = PlexPersonProfile(
            name: nonEmpty(dto.title),
            thumbURL: PlexRemoteImagePolicy.accept(dto.thumb),
            summary: nonEmpty(summary),
            birthday: PlexPersonDates.parse(dto.birthday),
            deathday: PlexPersonDates.parse(dto.deathday))
        return profile == PlexPersonProfile() ? nil : profile
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
