import SwiftUI
import UIKit

/// État de chargement d'une image Plex (équivalent de `AsyncImagePhase`).
enum PlexImagePhase {
    case empty
    case success(Image)
    case failure
}

/// Cache **mémoire uniquement** (jamais disque) : évite de retélécharger lors du défilement des
/// grilles sans réintroduire le jeton dans un cache persistant. Purgé par le système.
final class PlexImageMemoryCache: @unchecked Sendable {
    static let shared = PlexImageMemoryCache()
    private let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.countLimit = 200
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    /// Vide le cache (changement/retrait de serveur, « tout effacer » loi 25).
    func removeAll() { cache.removeAllObjects() }

    func store(_ image: UIImage, for url: URL) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: url as NSURL, cost: cost)
    }
}

/// État d'image d'une vue : `@MainActor`, une seule charge à la fois, annulable.
@MainActor
final class PlexImageModel: ObservableObject {
    @Published private(set) var phase: PlexImagePhase = .empty

    /// Charge `url` (annulation coopérative : une annulation ne change pas la phase).
    func load(_ url: URL?, loader: PlexImageLoader, cache: PlexImageMemoryCache) async {
        guard let url else { phase = .failure; return }
        if let cached = cache.image(for: url) {
            phase = .success(Image(uiImage: cached))
            return
        }
        phase = .empty
        do {
            let data = try await loader.data(from: url)
            try Task.checkCancellation()
            guard let image = UIImage(data: data) else { phase = .failure; return }
            cache.store(image, for: url)
            phase = .success(Image(uiImage: image))
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            phase = .failure   // aucun log : l'URL porte le jeton
        }
    }
}

/// Équivalent d'`AsyncImage` pour les images **Plex**, chargé via `PlexSession.uncached`
/// (aucun cache disque). La tâche est annulée à la disparition de la vue ou au changement d'URL
/// (`.task(id:)`). URL `nil` → phase `.failure` (le contenu affiche son repli).
struct PlexAsyncImage<Content: View>: View {
    let url: URL?
    let loader: PlexImageLoader
    let content: (PlexImagePhase) -> Content

    @StateObject private var model = PlexImageModel()

    init(url: URL?, loader: PlexImageLoader = .shared,
         @ViewBuilder content: @escaping (PlexImagePhase) -> Content) {
        self.url = url
        self.loader = loader
        self.content = content
    }

    var body: some View {
        content(model.phase)
            .task(id: url) {
                await model.load(url, loader: loader, cache: .shared)
            }
    }
}
