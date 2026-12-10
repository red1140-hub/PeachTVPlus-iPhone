import SwiftUI

/// Shell principal à onglets (une fois connecté) : **Accueil** (sous-onglets Direct / Films /
/// Séries) / Recherche / Favoris / Téléchargements / Réglages. Chaque onglet construit son propre
/// ViewModel à partir du conteneur. Voir `docs/PORT-SPEC.md §8`.
struct MainShell: View {
    let container: AppContainer
    @ObservedObject var session: SessionViewModel

    /// Onglet affiché. Démarrage **toujours sur Accueil** (déterministe : on ne laisse pas une
    /// restauration d'état rouvrir l'app sur un autre onglet). La section **Direct** est, elle,
    /// le défaut de `HomeView` (`section = 0`) → ouverture garantie sur Accueil / Direct.
    @State private var tab: ShellTab = .accueil

    var body: some View {
        TabView(selection: $tab) {
            HomeView(container: container)
                .tabItem { Image(systemName: "house").accessibilityLabel(Text("Accueil")) }
                .tag(ShellTab.accueil)

            PlexAwareSearchView(container: container)
                .tabItem { Image(systemName: "magnifyingglass").accessibilityLabel(Text("Recherche")) }
                .tag(ShellTab.recherche)

            FavoritesView(container: container)
                .tabItem { Image(systemName: "star").accessibilityLabel(Text("Favoris")) }
                .tag(ShellTab.favoris)

            DownloadsView(container: container)
                .tabItem { Image(systemName: "arrow.down.circle").accessibilityLabel(Text("Téléchargements")) }
                .tag(ShellTab.telechargements)

            SettingsView(session: session)
                .tabItem { Image(systemName: "gearshape").accessibilityLabel(Text("Réglages")) }
                .tag(ShellTab.reglages)
        }
        .tint(Theme.accent)
        // Conteneur disponible pour les écrans Plex (boutons de téléchargement) sans accès statique.
        .environment(\.appContainer, container)
    }
}

/// Onglets de la barre du bas, dans l'ordre d'affichage. `accueil` est le défaut au lancement.
private enum ShellTab: Hashable {
    case accueil, recherche, favoris, telechargements, reglages
}

/// Recherche + volet Plex : n'active la recherche Plex que si un serveur Plex est actif, et la
/// reconstruit quand le serveur actif change (`epoch`) pour viser le bon provider/jeton.
private struct PlexAwareSearchView: View {
    let container: AppContainer
    @ObservedObject private var plexAccess: PlexActiveAccessModel

    init(container: AppContainer) {
        self.container = container
        _plexAccess = ObservedObject(wrappedValue: container.plexAccess)
    }

    var body: some View {
        SearchView(container: container, plex: container.plexSearchAccess())
            .id(plexAccess.epoch)
    }
}
