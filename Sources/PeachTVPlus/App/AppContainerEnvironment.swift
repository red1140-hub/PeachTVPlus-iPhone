import SwiftUI

/// Injection du conteneur par l'environnement SwiftUI : remplace les accès statiques à
/// `AppContainer.shared` dans les écrans Plex (boutons de téléchargement). Posé une seule fois dans
/// `MainShell` ; `nil` hors shell (previews, tests) ⇒ téléchargement simplement indisponible.
private struct AppContainerKey: EnvironmentKey {
    static var defaultValue: AppContainer? { nil }
}

extension EnvironmentValues {
    var appContainer: AppContainer? {
        get { self[AppContainerKey.self] }
        set { self[AppContainerKey.self] = newValue }
    }
}
