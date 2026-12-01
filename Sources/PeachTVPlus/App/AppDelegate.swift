import UIKit

/// Capte le réveil background de l'`URLSession` de téléchargement : iOS relance l'app (ou la
/// réveille) quand des transferts background finissent et fournit un `completionHandler` à
/// appeler une fois les événements traités (voir `DownloadManager.urlSessionDidFinishEvents`).
final class AppDelegate: NSObject, UIApplicationDelegate {

    /// Initialise le contexte Google Cast une seule fois (no-op si GoogleCast absent).
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        CastBootstrap.configure()
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.backgroundIdentifier else {
            completionHandler()
            return
        }
        Task { @MainActor in
            AppContainer.shared?.downloadManager.backgroundCompletionHandler = completionHandler
        }
    }
}
