import Foundation

/// État de la diffusion Google Cast, partagé par la vraie implémentation (`GoogleCast`) et le
/// repli neutre : l'UI (`PlayerView`, `CastOverlay`) ne dépend que de ce type.
enum CastState: Equatable {
    case unavailable   // framework GoogleCast absent (simulateur / binaire non résolu) ou contexte non initialisé
    case disconnected  // disponible, aucune session
    case connecting
    case connected
}

/// Ce qu'on envoie au récepteur Cast. Logique **pure** (aucun import GoogleCast) → testable et
/// compilée dans les deux branches. Règle clé : le Chromecast **ne lit pas le `.ts` brut** →
/// on caste la variante HLS `.m3u8` (réutilise `StreamFormat.alternateURL`, comme l'Android).
///
/// ⚠️ Cette URL contient les identifiants Xtream : ne jamais la logguer ni la persister.
struct CastMediaPlan: Equatable {
    let url: URL
    let contentType: String
    let isLive: Bool

    static func make(for request: PlaybackRequest) -> CastMediaPlan {
        var url = request.url
        let ext = url.pathExtension.lowercased()

        if ext == "ts" {
            // .ts → .m3u8 (Live comme rattrapage).
            url = StreamFormat.alternateURL(for: url) ?? url
        } else if ext.isEmpty && request.isLive {
            // URL Live Xtream sans extension : le même flux existe en `.m3u8`.
            url = url.appendingPathExtension("m3u8")
        }

        return CastMediaPlan(url: url,
                             contentType: contentType(for: url, isLive: request.isLive),
                             isLive: request.isLive)
    }

    private static func contentType(for url: URL, isLive: Bool) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8":          return "application/x-mpegURL"
        case "mp4", "m4v":    return "video/mp4"
        case "mov":           return "video/mp4"
        case "webm":          return "video/webm"
        case "mkv":           return "video/x-matroska"   // support récepteur non garanti
        default:              return isLive ? "application/x-mpegURL" : "video/mp4"
        }
    }
}
