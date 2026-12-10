import Foundation

/// Politique des images **distantes** annoncées par un serveur Plex (ex. `Role.thumb` absolu
/// `https://metadata-static.plex.tv/...`). Une URL absolue vient d'un serveur potentiellement hostile :
/// on n'en garde que `https` vers `plex.tv` / `*.plex.tv`, sans identifiants d'URL, sans port exotique
/// et **sans jeton** (le jeton ne doit JAMAIS être ajouté à une URL d'image distante). Pure, testée.
enum PlexRemoteImagePolicy {
    /// URL acceptée, sinon `nil`.
    static func accept(_ urlString: String?) -> URL? {
        guard let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              raw.count <= 2048,
              let comps = URLComponents(string: raw),
              comps.scheme?.lowercased() == "https",
              comps.user == nil, comps.password == nil,
              comps.port == nil || comps.port == 443,
              let host = comps.host?.lowercased(),
              host == "plex.tv" || (host.hasSuffix(".plex.tv") && host.count > ".plex.tv".count),
              comps.fragment == nil
        else { return nil }
        // Défense : une URL distante qui porterait déjà un jeton est refusée (jamais chargée).
        if let items = comps.queryItems,
           items.contains(where: { $0.name.lowercased().contains("token") }) { return nil }
        return comps.url
    }
}
