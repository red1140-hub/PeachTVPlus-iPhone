import Foundation

/// Blob persisté : liste des serveurs **sans jeton** + serveur actif. Les jetons vivent dans des
/// items Keychain séparés (`token.<serverId>`), jamais dans ce blob ni en `UserDefaults`.
private struct PersistedPlexState: Codable, Equatable {
    var activeId: String?
    var servers: [PersistedPlexServer]
}

private struct PersistedPlexServer: Codable, Equatable {
    let id: String
    let name: String
    let address: String
    let isLocal: Bool
    /// Connexions candidates. **Optionnel** : un blob ancien (sans ce champ) se relit sans perte.
    /// URL nues — JAMAIS de jeton dans ce blob (le jeton vit en Keychain, item séparé).
    var connections: [PersistedConnection]?
}

private struct PersistedConnection: Codable, Equatable {
    let url: String
    let isLocal: Bool
    let isRelay: Bool
}

/// Stockage **chiffré** (Keychain `...ThisDeviceOnly`, non iCloud) des serveurs Plex, de leurs
/// jetons et du jeton de compte plex.tv optionnel. Thread-safe (les téléchargements background
/// lisent le jeton hors du main actor) : verrou **synchrone** uniquement, jamais tenu à travers
/// un `await`.
final class PlexCredentialStore: @unchecked Sendable {
    private let keychain: KeychainStore
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private let stateAccount = "servers.v1"
    private let accountTokenAccount = "plex.account"

    init(keychain: KeychainStore = KeychainStore(service: "com.peachtvplus.app.plex")) {
        self.keychain = keychain
    }

    // MARK: - API publique

    func servers() -> [PlexServer] {
        lock.lock(); defer { lock.unlock() }
        return loadState().servers.compactMap(Self.toServer)
    }

    func token(for serverId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return readString(account: tokenAccount(serverId))
    }

    /// Ajoute ou remplace un serveur (clé = `id`) et enregistre son jeton.
    func upsert(_ server: PlexServer, token: String) {
        lock.lock(); defer { lock.unlock() }
        // Jeton d'abord : si le blob échoue ensuite, on n'a pas de serveur sans jeton.
        do {
            try keychain.set(Data(token.utf8), account: tokenAccount(server.id))
        } catch {
            RedactingLogger.error("Keychain Plex: écriture du jeton échouée — \(error)")
            return
        }
        var state = loadState()
        let persisted = PersistedPlexServer(id: server.id, name: server.name,
                                            address: server.address.absoluteString,
                                            isLocal: server.isLocal,
                                            connections: server.connections.isEmpty ? nil
                                                : server.connections.map {
                                                    PersistedConnection(url: $0.url.absoluteString,
                                                                        isLocal: $0.isLocal, isRelay: $0.isRelay)
                                                })
        if let i = state.servers.firstIndex(where: { $0.id == server.id }) {
            state.servers[i] = persisted
        } else {
            state.servers.append(persisted)
        }
        if state.activeId == nil { state.activeId = server.id }   // 1er serveur = actif
        saveState(state)
    }

    /// Change l'adresse COURANTE d'un serveur (gagnante du résolveur). Refusée (retourne `false`, rien n'est
    /// écrit) si le serveur est inconnu ou si `address` n'est ni l'adresse actuelle ni l'une de ses
    /// connexions connues : le jeton ne doit jamais être redirigé vers un hôte arbitraire. `isLocal` suit la
    /// connexion retenue. Le jeton n'est ni lu ni écrit ici.
    @discardableResult
    func updateAddress(serverId: String, to address: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var state = loadState()
        guard let i = state.servers.firstIndex(where: { $0.id == serverId }),
              let newKey = PlexConnection.endpointKey(address) else { return false }
        let current = state.servers[i]
        // Relais http jamais retenu (défense en profondeur, comme `toServer`).
        let known = (current.connections ?? []).filter {
            !$0.isRelay || URL(string: $0.url)?.scheme?.lowercased() == "https"
        }
        let match = known.first { c in URL(string: c.url).flatMap(PlexConnection.endpointKey) == newKey }
        let isCurrent = URL(string: current.address).flatMap(PlexConnection.endpointKey) == newKey
        guard match != nil || isCurrent else { return false }
        // On persiste l'URL CONNUE (jamais celle de l'appelant : chemin / userinfo / query ignorés).
        let stored = match?.url ?? current.address
        state.servers[i] = PersistedPlexServer(id: current.id, name: current.name,
                                               address: stored,
                                               isLocal: match.map { $0.isLocal && !$0.isRelay } ?? current.isLocal,
                                               connections: current.connections)
        saveState(state)
        return true
    }

    /// Retire le serveur **et** son jeton. Si c'était le serveur actif, bascule sur le premier restant.
    func remove(serverId: String) {
        lock.lock(); defer { lock.unlock() }
        try? keychain.remove(account: tokenAccount(serverId))
        var state = loadState()
        state.servers.removeAll { $0.id == serverId }
        if state.activeId == serverId { state.activeId = state.servers.first?.id }
        saveState(state)
    }

    /// Serveur actif ; un id périmé (serveur retiré) retombe sur le premier serveur, `nil` si aucun.
    var activeServerId: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            let state = loadState()
            if let id = state.activeId, state.servers.contains(where: { $0.id == id }) { return id }
            return state.servers.first?.id
        }
        set {
            lock.lock(); defer { lock.unlock() }
            var state = loadState()
            state.activeId = newValue
            saveState(state)
        }
    }

    /// Jeton du compte plex.tv (optionnel, sert uniquement à découvrir les serveurs).
    var plexAccountToken: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            return readString(account: accountTokenAccount)
        }
        set {
            lock.lock(); defer { lock.unlock() }
            if let newValue, !newValue.isEmpty {
                do {
                    try keychain.set(Data(newValue.utf8), account: accountTokenAccount)
                } catch {
                    RedactingLogger.error("Keychain Plex: écriture du jeton de compte échouée — \(error)")
                }
            } else {
                try? keychain.remove(account: accountTokenAccount)
            }
        }
    }

    /// Efface tout (serveurs, jetons, jeton de compte) — retrait / loi 25.
    func wipeAll() {
        lock.lock(); defer { lock.unlock() }
        for server in loadState().servers {
            try? keychain.remove(account: tokenAccount(server.id))
        }
        try? keychain.remove(account: accountTokenAccount)
        try? keychain.remove(account: stateAccount)
        keychain.removeAll()    // filet : jetons orphelins si le blob serveurs était illisible
    }

    // MARK: - Interne (verrou déjà tenu)

    private func tokenAccount(_ serverId: String) -> String { "token.\(serverId)" }

    private func readString(account: String) -> String? {
        do {
            guard let data = try keychain.get(account: account) else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            RedactingLogger.error("Keychain Plex: lecture échouée — \(error)")
            return nil
        }
    }

    private func loadState() -> PersistedPlexState {
        let empty = PersistedPlexState(activeId: nil, servers: [])
        let data: Data?
        do {
            data = try keychain.get(account: stateAccount)
        } catch {
            // Échec transitoire (appareil verrouillé…) : ne rien effacer.
            RedactingLogger.error("Keychain Plex: lecture des serveurs échouée (transitoire) — \(error)")
            return empty
        }
        guard let data else { return empty }
        do {
            return try decoder.decode(PersistedPlexState.self, from: data)
        } catch {
            RedactingLogger.error("Keychain Plex: blob serveurs corrompu — réinitialisation")
            try? keychain.remove(account: stateAccount)
            return empty
        }
    }

    private func saveState(_ state: PersistedPlexState) {
        do {
            try keychain.set(try encoder.encode(state), account: stateAccount)
        } catch {
            RedactingLogger.error("Keychain Plex: sauvegarde des serveurs échouée — \(error)")
        }
    }

    private static func toServer(_ p: PersistedPlexServer) -> PlexServer? {
        guard let url = URL(string: p.address) else { return nil }
        let connections: [PlexConnection] = (p.connections ?? []).compactMap { c in
            guard let u = URL(string: c.url), PlexConnection.endpointKey(u) != nil else { return nil }
            if c.isRelay, u.scheme?.lowercased() != "https" { return nil }   // relais : https uniquement
            return PlexConnection(url: u, isLocal: c.isLocal, isRelay: c.isRelay)
        }
        return PlexServer(id: p.id, name: p.name, address: url, isLocal: p.isLocal, connections: connections)
    }
}
