import Foundation
import AVFoundation

/// Format d'image du lecteur plein écran (parité Android FIT → ZOOM → FILL).
/// Logique pure : le cycle, les libellés FR et le mapping AVFoundation sont testés ; le rendu réel
/// (couche AVPlayer / VLC) relève des moteurs.
enum PlayerResizeMode: CaseIterable, Equatable {
    /// Ajusté : image entière, bandes noires si le ratio diffère.
    case fit
    /// Zoom : l'image remplit l'écran en gardant son ratio (bords rognés).
    case zoom
    /// Rempli : l'image est étirée aux dimensions de l'écran (ratio non conservé).
    case fill

    /// Mode suivant dans le cycle Ajusté → Zoom → Rempli → Ajusté.
    var next: PlayerResizeMode {
        switch self {
        case .fit:  return .zoom
        case .zoom: return .fill
        case .fill: return .fit
        }
    }

    var label: String {
        switch self {
        case .fit:  return "Ajusté"
        case .zoom: return "Zoom"
        case .fill: return "Rempli"
        }
    }

    var systemImage: String {
        switch self {
        case .fit:  return "rectangle"
        case .zoom: return "rectangle.arrowtriangle.2.outward"
        case .fill: return "arrow.up.left.and.arrow.down.right"
        }
    }

    /// Équivalent `AVPlayerLayer.videoGravity`.
    var avGravity: AVLayerVideoGravity {
        switch self {
        case .fit:  return .resizeAspect
        case .zoom: return .resizeAspectFill
        case .fill: return .resize
        }
    }
}
