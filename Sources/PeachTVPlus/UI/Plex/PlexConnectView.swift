import SwiftUI
import UIKit

// Écran « Ajouter / reconnecter un serveur Plex » (Task 10).
//
// Voie principale = adresse du serveur + jeton X-Plex saisis à la main. Voie OPTIONNELLE =
// découverte via un jeton de compte plex.tv. Sécurité : jetons en `SecureField`, jamais logués,
// jamais en UserDefaults, jamais dans une URL persistée (le store les range en Keychain) ; HTTP
// en clair seulement après consentement PAR SERVEUR (`CleartextConsent`) ; aucun TrustAll.

/// Accès réseau de l'écran de connexion (injectable en test).
protocol PlexConnectBackend: Sendable {
    /// Appel léger authentifié (liste des bibliothèques). Lève `PlexError` (`.tokenExpired` = 401/403).
    func testConnection(server: PlexServer, token: String) async throws
    func discover(accountToken: String) async throws -> [PlexDiscoveredServer]
}

struct LivePlexConnectBackend: PlexConnectBackend {
    func testConnection(server: PlexServer, token: String) async throws {
        _ = try await LivePlexServerBackend().libraries(for: server, token: token)
    }

    func discover(accountToken: String) async throws -> [PlexDiscoveredServer] {
        try await PlexTVAPI(clientId: PlexClientIdentifier.current).discoverServers(accountToken: accountToken)
    }
}

@MainActor
final class PlexConnectViewModel: ObservableObject {
    @Published var name = ""
    @Published var address = "" {
        didSet {
            // Édition manuelle : l'id d'un serveur découvert devient périmé (adresse ≠ celle choisie).
            if !applyingSelection, address != oldValue { forcedServerId = nil }
        }
    }
    @Published var token = ""
    @Published var accountToken = ""
    /// Mémoriser le jeton du compte plex.tv en Keychain ? **Désactivé par défaut** (choix explicite).
    @Published var rememberAccountToken = false
    @Published private(set) var error: String?
    @Published private(set) var isWorking = false
    /// `true` : l'adresse est en http et l'hôte n'a pas encore reçu de consentement → la vue
    /// demande confirmation puis appelle `confirmCleartextAndSave()`.
    @Published var needsCleartextConsent = false
    @Published private(set) var discovered: [PlexDiscoveredServer] = []
    @Published private(set) var discoveryMessage: String?
    @Published private(set) var didSave = false

    let reconnecting: PlexServer?

    private let store: PlexCredentialStore
    private let backend: PlexConnectBackend
    private let consent: CleartextConsent
    private let center: NotificationCenter
    /// Identifiant imposé par un serveur découvert (stable côté plex.tv).
    private var forcedServerId: String?
    /// Serveur découvert choisi (avec toutes ses connexions) : sert à enregistrer la liste des connexions.
    private var discoveredServer: PlexServer?
    private var applyingSelection = false
    /// Résolveur de connexion (D4b). `nil` ⇒ aucune résolution (comportement historique : adresse unique).
    private let resolve: PlexResolveFunction?

    init(store: PlexCredentialStore,
         backend: PlexConnectBackend,
         consent: CleartextConsent = CleartextConsent(),
         reconnecting: PlexServer? = nil,
         center: NotificationCenter = .default,
         resolve: PlexResolveFunction? = nil) {
        self.store = store
        self.backend = backend
        self.consent = consent
        self.reconnecting = reconnecting
        self.center = center
        self.resolve = resolve
        if let reconnecting {
            name = reconnecting.name
            address = reconnecting.address.absoluteString
        }
    }

    var hasStoredAccountToken: Bool { (store.plexAccountToken ?? "").isEmpty == false }

    /// Hôte http concerné par la demande de consentement (pour le message de la boîte de dialogue).
    var cleartextHost: String { Self.parseAddress(address)?.host ?? "" }

    /// Hygiène mémoire : retire les secrets saisis des champs.
    func clearSecrets() {
        token = ""
        accountToken = ""
    }

    /// L'utilisateur refuse le HTTP : on abandonne la demande et on purge les secrets.
    func cancelCleartext() {
        needsCleartextConsent = false
        clearSecrets()
    }

    // MARK: - Validation (pure)

    /// Adresse saisie → URL de base `http(s)://hôte[:port]`. `nil` si schéma ≠ http/https, hôte
    /// vide, ou identifiants intégrés (`user:pass@`). Chemin/requête/fragment sont écartés.
    static func parseAddress(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              URLGuard.allowedSchemes.contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        components.scheme = scheme
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url, URLGuard.isPlayable(url) else { return nil }
        return url
    }

    /// Heuristique « serveur local » : localhost, `.local`, IPv4 privée.
    static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10
            || parts[0] == 127
            || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 169 && parts[1] == 254)
    }

    // MARK: - Connexion manuelle

    /// Valide, teste puis enregistre. `false` + `error` (ou `needsCleartextConsent`) en cas d'échec.
    @discardableResult
    func addManualServer() async -> Bool {
        await save(cleartextAccepted: false)
    }

    /// Appelée par la vue après l'accord de l'utilisateur pour le HTTP vers cet hôte.
    @discardableResult
    func confirmCleartextAndSave() async -> Bool {
        needsCleartextConsent = false
        return await save(cleartextAccepted: true)
    }

    private func save(cleartextAccepted: Bool) async -> Bool {
        guard !isWorking else { return false }
        error = nil
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.parseAddress(address) else {
            return failed(String(localized: "Adresse invalide. Utilise http:// ou https:// suivi de l'adresse du serveur (ex. http://192.168.1.10:32400)."))
        }
        guard !secret.isEmpty else {
            return failed(String(localized: "Entre le jeton X-Plex du serveur."))
        }
        let host = url.host ?? ""
        // Consentement HTTP : `PlexAPI` le vérifie à l'envoi, donc il doit exister pendant le test.
        // On l'accorde juste avant et on le RETIRE si le test (ou l'enregistrement) échoue :
        // aucun consentement orphelin.
        var grantedNow = false
        if url.scheme == "http", !consent.hasConsented(host: host) {
            guard cleartextAccepted else {
                needsCleartextConsent = true        // demande en attente : on garde l'id choisi
                return false
            }
            consent.grant(host: host)
            grantedNow = true
        }
        func rollbackConsent() { if grantedNow { consent.revoke(host: host) } }

        let server = makeServer(url: url, host: host)
        isWorking = true
        defer { isWorking = false }
        do {
            try await backend.testConnection(server: server, token: secret)
        } catch is CancellationError {
            rollbackConsent()
            forcedServerId = nil
            return false
        } catch let plex as PlexError {
            rollbackConsent()
            switch plex {
            case .tokenExpired:
                return failed(String(localized: "Jeton refusé par le serveur. Vérifie le jeton X-Plex."))
            default:
                return failed(plex.frenchMessage)
            }
        } catch {
            rollbackConsent()
            return failed(String(localized: "Serveur injoignable. Vérifie l'adresse et le réseau."))
        }

        store.upsert(server, token: secret)
        guard store.token(for: server.id) == secret else {
            rollbackConsent()
            return failed(String(localized: "Impossible d'enregistrer le jeton dans le trousseau de l'appareil."))
        }
        token = ""                                   // ne garde pas le secret en mémoire de la vue
        forcedServerId = nil
        discoveredServer = nil
        didSave = true
        if store.activeServerId == server.id {
            center.post(name: .plexActiveServerDidChange, object: nil)
        }
        return true
    }

    /// Échec réel : message + l'id d'un serveur découvert devient périmé (jamais réutilisé à l'aveugle).
    private func failed(_ message: String) -> Bool {
        error = message
        forcedServerId = nil
        discoveredServer = nil
        return false
    }

    /// Message FR d'un échec de résolution d'un serveur découvert. Le jeton ici vient de plex.tv pour CE
    /// serveur : on invite à vérifier le jeton / relancer la recherche, pas à « corriger dans les serveurs ».
    static func message(for issue: PlexConnectionIssue) -> String {
        switch issue {
        case .tokenInvalid:
            return String(localized: "Jeton refusé par le serveur. Vérifie le jeton X-Plex.")
        case .accessDenied, .localOnly, .consentMissing, .identityMismatch, .unreachable:
            return issue.message
        }
    }

    /// Identité du serveur : découvert choisi explicitement > reconnexion > serveur déjà connu à
    /// cette adresse > nouveau. Invariant : l'id enregistré correspond à l'adresse/au jeton affichés.
    private func makeServer(url: URL, host: String) -> PlexServer {
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = store.servers().first { $0.address.absoluteString == url.absoluteString }
        let id = forcedServerId ?? reconnecting?.id ?? existing?.id ?? UUID().uuidString
        let finalName = typedName.isEmpty ? (reconnecting?.name ?? existing?.name ?? host) : typedName
        // Connexions connues de CE serveur (découvert, reconnexion, déjà enregistré) — seulement si l'adresse
        // retenue en fait partie ; sinon c'est une saisie manuelle (une seule adresse).
        let pool: [PlexConnection] = [discoveredServer, reconnecting, store.servers().first { $0.id == id }]
            .compactMap { $0 }
            .first { $0.id == id && !$0.connections.isEmpty }?.connections ?? []
        let key = PlexConnection.endpointKey(url)
        let chosen = pool.first { PlexConnection.endpointKey($0.url) == key }
        return PlexServer(id: id, name: finalName, address: url,
                          isLocal: chosen.map { $0.isLocal && !$0.isRelay } ?? Self.isLocalHost(host),
                          connections: chosen == nil ? [] : pool)
    }

    // MARK: - Découverte plex.tv (optionnelle)

    @discardableResult
    func discoverViaPlexAccount() async -> [PlexDiscoveredServer] {
        let secret = accountToken.trimmingCharacters(in: .whitespacesAndNewlines)
        discoveryMessage = nil
        discovered = []
        guard !secret.isEmpty else {
            discoveryMessage = String(localized: "Entre le jeton de ton compte plex.tv.")
            return []
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let found = try await backend.discover(accountToken: secret)
            if rememberAccountToken { store.plexAccountToken = secret }   // choix explicite uniquement
            accountToken = ""
            discovered = found
            if found.isEmpty {
                discoveryMessage = String(localized: "Aucun serveur trouvé sur ce compte.")
            }
            return found
        } catch is CancellationError {
            return []
        } catch PlexError.tokenExpired {
            discoveryMessage = String(localized: "Jeton de compte refusé par plex.tv.")
            return []
        } catch {
            discoveryMessage = String(localized: "plex.tv est injoignable. Réessaie plus tard.")
            return []
        }
    }

    /// Relance la découverte avec le jeton de compte déjà mémorisé (Keychain).
    @discardableResult
    func discoverWithStoredAccount() async -> [PlexDiscoveredServer] {
        guard let stored = store.plexAccountToken, !stored.isEmpty else { return [] }
        accountToken = stored
        let found = await discoverViaPlexAccount()
        accountToken = ""                         // succès comme échec : pas de secret dans le champ
        return found
    }

    /// Fin de la liaison par PIN (plex.tv/link) : le jeton reçu devient le jeton de COMPTE (Keychain
    /// `ThisDeviceOnly`, comme la saisie manuelle « Mémoriser »), puis enchaîne la découverte des
    /// serveurs existante. Le jeton ne transite par aucun champ de saisie ni état publié.
    func completeLink(accountToken token: String) async {
        guard !token.isEmpty else { return }
        store.plexAccountToken = token
        discoveryMessage = nil
        discovered = []
        isWorking = true
        defer { isWorking = false }
        do {
            let found = try await backend.discover(accountToken: token)
            discovered = found
            discoveryMessage = found.isEmpty
                ? String(localized: "Compte Plex lié, mais aucun serveur n'est associé à ce compte. Vérifie qu'un serveur Plex est connecté à ce compte, ou utilise la connexion manuelle.")
                : nil
        } catch is CancellationError {
            return
        } catch PlexError.tokenExpired {
            discoveryMessage = String(localized: "Compte lié, mais plex.tv a refusé le jeton. Relance la connexion.")
        } catch {
            discoveryMessage = String(localized: "Compte lié, mais la liste des serveurs est indisponible. Utilise « Chercher avec le compte mémorisé » plus tard.")
        }
    }

    func forgetAccountToken() {
        store.plexAccountToken = nil
        accountToken = ""
        discovered = []
    }

    /// Choisit un serveur découvert : pré-remplit adresse/nom, **résout la meilleure connexion** (la gagnante
    /// devient l'adresse enregistrée) puis enregistre avec SON jeton d'accès. Les 7 issues du résolveur sont
    /// traitées ; `.consentMissing` retombe sur la voie manuelle (demande de consentement HTTP).
    @discardableResult
    func selectDiscovered(_ item: PlexDiscoveredServer) async -> Bool {
        guard !isWorking else { return false }
        error = nil
        applyingSelection = true
        name = item.server.name
        address = item.server.address.absoluteString
        applyingSelection = false
        token = item.accessToken
        forcedServerId = item.server.id        // l'id choisi explicitement gagne, même en reconnexion
        discoveredServer = item.server

        if let resolve, !item.server.connections.isEmpty {
            isWorking = true
            let resolution = await resolve(item.server, item.accessToken)
            isWorking = false
            if Task.isCancelled { return false }        // résultat sans valeur : rien à afficher
            switch resolution {
            case .resolved(let connection):
                applyingSelection = true
                address = connection.url.absoluteString  // la gagnante devient `address`
                applyingSelection = false
            case .consentMissing:
                break                                    // voie manuelle : la demande de consentement HTTP suit
            case .unauthorized, .accessDenied, .localOnly, .identityMismatch, .unreachable:
                guard let issue = PlexConnectionIssue(resolution) else { return false }
                return failed(Self.message(for: issue))
            }
        }
        return await addManualServer()
    }
}

struct PlexConnectView: View {
    @StateObject private var vm: PlexConnectViewModel
    @StateObject private var link: PlexLinkViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showDiscovery = false
    @State private var codeCopied = false

    init(store: PlexCredentialStore,
         reconnecting: PlexServer? = nil,
         backend: PlexConnectBackend = LivePlexConnectBackend(),
         resolve: PlexResolveFunction? = PlexConnectionSettler.liveResolve(),
         linkClient: PlexLinkClient = PlexLinkAPI()) {
        let connect = PlexConnectViewModel(store: store, backend: backend,
                                           reconnecting: reconnecting, resolve: resolve)
        _vm = StateObject(wrappedValue: connect)
        _link = StateObject(wrappedValue: PlexLinkViewModel(client: linkClient, onToken: { token in
            await connect.completeLink(accountToken: token)
        }))
    }

    var body: some View {
        Form {
            linkSection
            discoveredSection
            manualSection
            discoverySection
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(vm.reconnecting == nil
                         ? Text("Ajouter un serveur")
                         : Text("Reconnecter le serveur"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(Text("Connexion non chiffrée"),
                            isPresented: $vm.needsCleartextConsent,
                            titleVisibility: .visible) {
            Button("Autoriser HTTP pour ce serveur") {
                Task { if await vm.confirmCleartextAndSave() { dismiss() } }
            }
            Button("Annuler", role: .cancel) { vm.cancelCleartext() }
        } message: {
            Text("Le serveur \(vm.cleartextHost) utilise HTTP : le jeton et le contenu circulent sans chiffrement sur ton réseau. Acceptable pour un serveur sur ton réseau local.")
        }
        .onDisappear {
            vm.clearSecrets()
            link.cancel()                // ferme l'écran → Task annulée, plus aucune requête de sondage
        }
    }

    // MARK: Liaison par PIN (plex.tv/link)

    private var linkSection: some View {
        Section {
            switch link.state {
            case .idle, .linked:
                Button {
                    link.start()
                } label: {
                    Label("Se connecter avec Plex", systemImage: "person.badge.key")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(vm.isWorking)
            case .requesting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Demande du code à plex.tv…")
                }
                Button("Annuler", role: .cancel) { link.cancel() }
            case .waiting(let code):
                VStack(spacing: 12) {
                    Text("Va sur plex.tv/link et entre ce code :")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                    Text(verbatim: code)
                        .font(.system(size: 44, weight: .bold, design: .monospaced))
                        .tracking(6)
                        .textSelection(.enabled)
                        .accessibilityLabel(Text("Code Plex : \(code.map(String.init).joined(separator: " "))"))
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("En attente de la liaison…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                Button {
                    openURL(PlexLinkAPI.linkPageURL)
                } label: {
                    Label("Ouvrir plex.tv/link", systemImage: "safari")
                }
                Button {
                    UIPasteboard.general.string = code
                    codeCopied = true
                } label: {
                    Label(codeCopied ? "Code copié" : "Copier le code", systemImage: "doc.on.doc")
                }
                Button("Annuler", role: .cancel) { link.cancel(); codeCopied = false }
            case .failed(let message):
                Label {
                    Text(verbatim: message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.subheadline)
                .foregroundStyle(.red)
                Button("Demander un nouveau code") { codeCopied = false; link.start() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        } header: {
            Text("Connexion avec Plex")
        } footer: {
            Text("Méthode officielle : tu saisis un code sur plex.tv/link, sans copier de jeton. Le jeton du compte est stocké chiffré sur cet appareil uniquement.")
        }
    }

    /// Serveurs trouvés (par liaison ou par jeton de compte saisi) — une seule liste pour les deux voies.
    @ViewBuilder
    private var discoveredSection: some View {
        if !vm.discovered.isEmpty || (vm.discoveryMessage != nil && !showDiscovery) {
            Section {
                if let message = vm.discoveryMessage, !showDiscovery {
                    Text(verbatim: message).font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(vm.discovered, id: \.server.id) { item in
                    Button {
                        Task { if await vm.selectDiscovered(item) { dismiss() } }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.server.name)         // donnée serveur : jamais interprétée
                                .foregroundStyle(.primary)
                            Text(item.server.isLocal ? "Local" : "Distant")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(vm.isWorking)
                }
            } header: {
                Text("Serveurs trouvés")
            }
        }
    }

    // MARK: Manuel

    private var manualSection: some View {
        Section {
            TextField("Nom (facultatif)", text: $vm.name)
                .textInputAutocapitalization(.words)
            TextField("Adresse du serveur", text: $vm.address)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityHint(Text("Par exemple http://192.168.1.10:32400"))
            SecureField("Jeton X-Plex", text: $vm.token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if let message = vm.error {
                Label {
                    Text(verbatim: message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.subheadline)
                .foregroundStyle(.red)
                .accessibilityAddTraits(.isStaticText)
            }
            Button {
                Task { if await vm.addManualServer() { dismiss() } }
            } label: {
                HStack {
                    if vm.isWorking { ProgressView().controlSize(.small) }
                    Text("Tester et enregistrer")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(vm.isWorking)
        } header: {
            Text("Connexion manuelle")
        } footer: {
            Text("Le jeton se trouve dans Plex Web : ouvre un élément, menu « Obtenir les informations », « Afficher le XML », puis copie la valeur X-Plex-Token de l'adresse. Il est stocké chiffré sur cet appareil uniquement.")
        }
    }

    // MARK: plex.tv (optionnel)

    private var discoverySection: some View {
        Section {
            DisclosureGroup(isExpanded: $showDiscovery) {
                SecureField("Jeton du compte plex.tv", text: $vm.accountToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("Mémoriser le jeton du compte", isOn: $vm.rememberAccountToken)
                    .tint(Theme.accent)
                Text("Sert aussi à afficher la biographie des acteurs (service de métadonnées Plex), seulement si tu actives cette option dans Réglages > Plex.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Chercher mes serveurs") {
                    Task { await vm.discoverViaPlexAccount() }
                }
                .disabled(vm.isWorking)
                if vm.hasStoredAccountToken {
                    Button("Chercher avec le compte mémorisé") {
                        Task { await vm.discoverWithStoredAccount() }
                    }
                    .disabled(vm.isWorking)
                    Button("Oublier le jeton du compte", role: .destructive) {
                        vm.forgetAccountToken()
                    }
                }
                if let message = vm.discoveryMessage {
                    Text(verbatim: message).font(.subheadline).foregroundStyle(.secondary)
                }
            } label: {
                Label("Trouver mes serveurs automatiquement", systemImage: "magnifyingglass")
            }
        } footer: {
            Text("Facultatif. Le jeton de compte sert uniquement à lister tes serveurs ; la connexion manuelle suffit.")
        }
    }
}
