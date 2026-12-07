import SwiftUI

// Task 14 : présentation CENTRALISÉE des états vides / erreurs du module Plex.
// Un seul endroit de vérité pour les libellés FR (« Réessayer », « Reconnecter ce serveur »…).
// Aucune logique de chargement ici : les view models (et leurs tests) ne sont pas touchés.

/// Écran / zone qui affiche l'état : détermine les libellés « vide » / « aucun serveur ».
enum PlexStateContext: Equatable {
    case home
    case library(unwatchedOnly: Bool)
    case actorTitles
    case movieDetail
    case seriesSeasons
    case seriesEpisodes
    case serverLibraries
}

/// Action qui résout l'état.
enum PlexStateAction: Equatable {
    case noAction
    case retry        // « Réessayer »
    case reconnect    // « Reconnecter ce serveur » (jeton expiré)
    case addServer    // « Ajouter un serveur » (ouvre `PlexServersView`)
}

/// Gravité visuelle : le jeton expiré est **distinct** de l'erreur générique.
enum PlexStateTone: Equatable {
    case neutral, tokenExpired, error
}

/// Contenu affichable pur (testable) dérivé d'un `PlexLoadPhase`.
struct PlexStateContent: Equatable {
    let icon: String
    let title: String
    let detail: String
    let action: PlexStateAction
    let tone: PlexStateTone

    /// `nil` pour `.loading` / `.loaded` (rien à signaler : l'écran affiche son contenu).
    static func make(phase: PlexLoadPhase, context: PlexStateContext) -> PlexStateContent? {
        switch phase {
        case .loading, .loaded:
            return nil
        case .tokenExpired:
            return PlexStateContent(
                icon: "key.slash",
                title: String(localized: "Jeton Plex expiré"),
                detail: String(localized: "Le jeton Plex est expiré ou invalide."),
                action: .reconnect, tone: .tokenExpired)
        case .error(let text):
            return PlexStateContent(
                icon: "exclamationmark.triangle",
                title: String(localized: "Erreur Plex"),
                detail: text.isEmpty ? String(localized: "Une erreur est survenue.") : text,
                action: .retry, tone: .error)
        case .noServer:
            return noServer(context)
        case .empty:
            return empty(context)
        }
    }

    private static func noServer(_ context: PlexStateContext) -> PlexStateContent {
        switch context {
        case .home:
            return PlexStateContent(
                icon: "server.rack",
                title: String(localized: "Aucun serveur Plex"),
                detail: String(localized: "Ajoute un serveur Plex pour parcourir ta bibliothèque."),
                action: .addServer, tone: .neutral)
        case .library:
            return PlexStateContent(
                icon: "server.rack",
                title: String(localized: "Aucun serveur Plex actif"),
                detail: String(localized: "Choisis un serveur Plex pour parcourir cette bibliothèque."),
                action: .noAction, tone: .neutral)
        case .actorTitles:
            return PlexStateContent(
                icon: "server.rack",
                title: String(localized: "Aucun serveur Plex actif"),
                detail: String(localized: "Choisis un serveur Plex pour voir les titres de cet acteur."),
                action: .noAction, tone: .neutral)
        case .movieDetail, .seriesSeasons, .seriesEpisodes, .serverLibraries:
            return PlexStateContent(
                icon: "server.rack",
                title: String(localized: "Aucun serveur Plex actif"),
                detail: String(localized: "Choisis un serveur Plex actif."),
                action: .noAction, tone: .neutral)
        }
    }

    private static func empty(_ context: PlexStateContext) -> PlexStateContent {
        switch context {
        case .home:
            return PlexStateContent(
                icon: "tray",
                title: String(localized: "Rien à afficher"),
                detail: String(localized: "Le serveur Plex n'a renvoyé aucune rangée pour l'instant."),
                action: .retry, tone: .neutral)
        case .library(let unwatchedOnly):
            return PlexStateContent(
                icon: "tray",
                title: String(localized: "Bibliothèque vide"),
                detail: unwatchedOnly
                    ? String(localized: "Aucun titre non vu dans cette bibliothèque.")
                    : String(localized: "Cette bibliothèque ne contient aucun titre."),
                action: unwatchedOnly ? .noAction : .retry, tone: .neutral)
        case .actorTitles:
            return PlexStateContent(
                icon: "person.crop.rectangle.stack",
                title: String(localized: "Aucun titre"),
                detail: String(localized: "Aucun titre de cet acteur sur ce serveur."),
                action: .noAction, tone: .neutral)
        case .movieDetail:
            return PlexStateContent(
                icon: "film",
                title: String(localized: "Aucune information"),
                detail: String(localized: "Cette fiche ne contient aucune information."),
                action: .noAction, tone: .neutral)
        case .seriesSeasons:
            return PlexStateContent(
                icon: "tv",
                title: String(localized: "Aucune saison"),
                detail: String(localized: "Aucune saison disponible."),
                action: .noAction, tone: .neutral)
        case .seriesEpisodes:
            return PlexStateContent(
                icon: "tv",
                title: String(localized: "Aucun épisode"),
                detail: String(localized: "Aucun épisode dans cette saison."),
                action: .noAction, tone: .neutral)
        case .serverLibraries:
            return PlexStateContent(
                icon: "books.vertical",
                title: String(localized: "Aucune bibliothèque"),
                detail: String(localized: "Aucune bibliothèque de films ou de séries sur ce serveur."),
                action: .noAction, tone: .neutral)
        }
    }
}

/// Vue d'état réutilisable. `.fullScreen` = écran entier (`ContentUnavailableView` natif) ;
/// `.inline` = bandeau dans une liste / fiche. Mêmes libellés et mêmes actions dans les deux.
struct PlexStateView: View {
    enum Style { case fullScreen, inline }

    let phase: PlexLoadPhase
    let context: PlexStateContext
    var style: Style = .fullScreen
    /// Action « Réessayer » (le bouton n'apparaît que si fournie).
    var onRetry: (() -> Void)? = nil
    /// Pour « Reconnecter ce serveur » → `PlexConnectView(store:reconnecting:)`.
    var store: PlexCredentialStore? = nil
    var server: PlexServer? = nil
    /// Sans store (accueil) : lien « Corriger » vers `PlexServersView`.
    var allowServersFallback: Bool = false

    var body: some View {
        if let content = PlexStateContent.make(phase: phase, context: context) {
            switch style {
            case .fullScreen: fullScreen(content)
            case .inline:     inline(content)
            }
        }
    }

    private func tint(_ tone: PlexStateTone) -> Color {
        switch tone {
        case .neutral:      return Theme.accent
        case .tokenExpired: return .orange
        case .error:        return .red
        }
    }

    private func fullScreen(_ content: PlexStateContent) -> some View {
        ContentUnavailableView {
            Label(content.title, systemImage: content.icon)
                .foregroundStyle(tint(content.tone))
        } description: {
            Text(verbatim: content.detail)      // peut contenir un texte serveur : jamais interprété
        } actions: {
            actionButton(content.action, prominent: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func inline(_ content: PlexStateContent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(content.title, systemImage: content.icon)
                .font(content.tone == .neutral ? .subheadline : .headline)
                .foregroundStyle(content.tone == .neutral ? Color.secondary : tint(content.tone))
            Text(verbatim: content.detail).font(.subheadline).foregroundStyle(.secondary)
            actionButton(content.action, prominent: content.action != .retry)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func actionButton(_ action: PlexStateAction, prominent: Bool) -> some View {
        switch action {
        case .noAction:
            EmptyView()
        case .retry:
            if let onRetry {
                if prominent {
                    Button(String(localized: "Réessayer"), action: onRetry)
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                } else {
                    Button(String(localized: "Réessayer"), action: onRetry)
                        .buttonStyle(.bordered).tint(Theme.accent)
                }
            }
        case .reconnect:
            if let store {
                NavigationLink(String(localized: "Reconnecter ce serveur")) {
                    PlexConnectView(store: store, reconnecting: server)
                }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
            } else if allowServersFallback {
                NavigationLink(String(localized: "Corriger")) { PlexServersView(store: store) }
                    .buttonStyle(.borderedProminent).tint(Theme.accent)
            }
        case .addServer:
            NavigationLink(String(localized: "Ajouter un serveur")) { PlexServersView(store: store) }
                .buttonStyle(.borderedProminent).tint(Theme.accent)
        }
    }
}

extension PlexLibrariesPhase {
    /// Passerelle vers `PlexLoadPhase` pour réutiliser `PlexStateView` (`.idle` = rien à afficher).
    var asLoadPhase: PlexLoadPhase {
        switch self {
        case .idle, .loading: return .loading
        case .loaded:         return .loaded
        case .empty:          return .empty
        case .tokenExpired:   return .tokenExpired
        case .error(let text): return .error(text)
        }
    }
}
