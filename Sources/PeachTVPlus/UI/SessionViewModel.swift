import Foundation
import Combine

/// État de session + routage (login ↔ shell) et gestion multi-listes. Expose au-dessus du
/// `XtreamRepository` une surface observable pour SwiftUI. Applique le garde-fou **HTTPS
/// d'abord** : un serveur HTTP exige le consentement explicite avant tout envoi d'identifiants.
@MainActor
final class SessionViewModel: ObservableObject {

    @Published private(set) var isLoggedIn: Bool
    @Published private(set) var playlists: [Playlist]
    @Published private(set) var activeId: String?
    @Published var isWorking = false
    @Published var errorMessage: String?
    /// Passe à `true` quand un serveur HTTP non consenti bloque le login → l'UI demande l'accord.
    @Published var pendingCleartextHost: String?
    /// Idem pour un lien M3U en `http://` (HTTPS essayé d'abord) → alerte de consentement dédiée.
    @Published var pendingM3uCleartextHost: String?

    let container: AppContainer
    private var repo: XtreamRepository { container.repository }

    init(container: AppContainer) {
        self.container = container
        self.isLoggedIn = container.repository.isLoggedIn
        self.playlists = container.repository.playlists
        self.activeId = container.repository.activePlaylist?.id
    }

    /// Connexion / ajout d'une liste. `allowCleartext` accorde le consentement HTTP pour l'hôte.
    @discardableResult
    func login(server: String, username: String, password: String, allowCleartext: Bool = false) async -> Bool {
        errorMessage = nil
        guard let creds = XtreamCredentials.normalize(server: server, username: username, password: password) else {
            errorMessage = String(localized: "Adresse de serveur invalide.")
            return false
        }

        if !creds.isSecure, let host = creds.host {
            if container.consent.hasConsented(host: host) || allowCleartext {
                container.consent.grant(host: host)
            } else {
                pendingCleartextHost = host
                return false
            }
        }

        isWorking = true
        defer { isWorking = false }

        let result = await repo.login(creds)
        switch result {
        case .success:
            container.refreshVault()
            refresh()
            return true
        case .invalidCredentials:
            errorMessage = String(localized: "Identifiants invalides.")
        case .expired:
            errorMessage = String(localized: "Cet abonnement est expiré.")
        case .networkError(let message):
            errorMessage = String(localized: "Problème réseau : \(message)")
        }
        return false
    }

    /// Ajout d'une liste **M3U (lien)**. HTTPS d'abord : un lien `http://` est d'abord tenté en
    /// `https://` ; si cet essai échoue (réseau — pas contenu vide, pas doublon), il faut le
    /// consentement HTTP de l'hôte (`pendingM3uCleartextHost` ⇒ l'UI demande, puis rappelle avec
    /// `allowCleartext: true`). Les messages n'incluent **jamais** le lien. Le lien n'est conservé
    /// dans aucun état du view-model (l'appelant vide son champ au succès).
    @discardableResult
    func addM3u(link raw: String, allowCleartext: Bool = false) async -> Bool {
        errorMessage = nil
        guard let link = M3uLink.normalize(raw) else {
            errorMessage = Self.message(for: .invalidLink)
            return false
        }
        let https = M3uLink.httpsVariant(link)
        if repo.hasM3uLink(link) || (https.map(repo.hasM3uLink) ?? false) {
            errorMessage = Self.message(for: .duplicate)
            return false
        }

        isWorking = true
        defer { isWorking = false }

        var result: M3uAddResult
        if let https, !allowCleartext {
            result = await repo.addM3uPlaylist(link: https)
            if result == .networkError {
                // HTTPS inaccessible → bascule HTTP, seulement avec consentement de l'hôte.
                guard let host = M3uLink.host(link) else { errorMessage = Self.message(for: .invalidLink); return false }
                guard container.consent.hasConsented(host: host) else {
                    pendingM3uCleartextHost = host
                    return false
                }
                result = await repo.addM3uPlaylist(link: link)
            }
        } else {
            if !M3uLink.isSecure(link) {
                guard let host = M3uLink.host(link) else { errorMessage = Self.message(for: .invalidLink); return false }
                if allowCleartext {
                    container.consent.grant(host: host)     // consentement explicite (alerte)
                } else if !container.consent.hasConsented(host: host) {
                    pendingM3uCleartextHost = host
                    return false
                }
            }
            result = await repo.addM3uPlaylist(link: link)
        }

        if result == .success {
            container.refreshVault()
            refresh()
            return true
        }
        errorMessage = Self.message(for: result)
        return false
    }

    private static func message(for result: M3uAddResult) -> String {
        switch result {
        case .success:
            return ""
        case .invalidLink:
            return String(localized: "Lien invalide : entrez une adresse http:// ou https://.")
        case .duplicate:
            return String(localized: "Cette playlist M3U est déjà dans vos listes de lecture.")
        case .emptyPlaylist:
            return String(localized: "Ce lien ne contient aucune chaîne lisible (playlist M3U vide ou invalide).")
        case .cleartextNotConsented:
            return String(localized: "Connexion HTTP non autorisée pour cet hôte.")
        case .networkError:
            return String(localized: "Impossible de télécharger cette playlist. Vérifiez le lien et votre connexion.")
        }
    }

    /// Édite une liste **existante** (adresse / utilisateur / mot de passe) sans la recréer.
    /// Pas de requête réseau : les identifiants sont utilisés paresseusement (coffre + fabrique
    /// d'URL) ; une erreur éventuelle apparaîtra à la prochaine lecture/synchro. `allowCleartext`
    /// accorde le consentement HTTP si la nouvelle adresse est en clair.
    @discardableResult
    func updatePlaylist(oldId: String, server: String, username: String,
                        password: String, allowCleartext: Bool = false) -> Bool {
        errorMessage = nil
        // Une liste M3U ne s'édite jamais (garde dans le code, pas seulement dans l'UI).
        guard playlists.first(where: { $0.id == oldId })?.kind == .xtream else {
            errorMessage = String(localized: "Cette liste ne peut pas être modifiée.")
            return false
        }
        guard let creds = XtreamCredentials.normalize(server: server, username: username, password: password) else {
            errorMessage = String(localized: "Adresse de serveur invalide.")
            return false
        }
        if !creds.isSecure, let host = creds.host {
            if container.consent.hasConsented(host: host) || allowCleartext {
                container.consent.grant(host: host)
            } else {
                pendingCleartextHost = host
                return false
            }
        }
        repo.updatePlaylist(oldId: oldId, to: creds)
        container.refreshVault()
        refresh()
        return true
    }

    func switchTo(_ id: String) {
        repo.setActivePlaylist(id)
        container.refreshVault()
        refresh()
    }

    func remove(_ id: String) {
        container.removePlaylist(id)
        refresh()
    }

    func logout() {
        for playlist in repo.playlists { container.removePlaylist(playlist.id) }
        refresh()
    }

    private func refresh() {
        isLoggedIn = repo.isLoggedIn
        playlists = repo.playlists
        activeId = repo.activePlaylist?.id
    }
}
