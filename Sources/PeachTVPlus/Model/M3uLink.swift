import Foundation

/// Normalisation et lecture d'un **lien de playlist M3U** (secret : il peut contenir un jeton
/// ou des identifiants). Logique **pure** (aucune E/S, aucun log). Équivalent du `M3uLink`
/// Android. Allowlist de schémas : `http` / `https` uniquement (jamais `file:`, `javascript:`,
/// `content:`, `data:`, `ftp:`…). Voir `docs/superpowers/specs/2026-12-09-m3u-source-portage.md §2.2`.
enum M3uLink {

    private static let allowedSchemes: Set<String> = ["http", "https"]

    /// `schéma:reste` SANS `//` (hors « hôte:port ») → refus net plutôt que préfixe `http://`.
    private static let schemeLike = try! NSRegularExpression(
        pattern: "^[A-Za-z][A-Za-z0-9+.-]*:(?!\\d+(/|$))")

    /// Normalise une saisie libre. `nil` si invalide (vide, caractère de contrôle, schéma hors
    /// allowlist, hôte absent). Sinon l'URL canonique (`absoluteString`).
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !containsControl(trimmed) else { return nil }

        var candidate = trimmed
        if !candidate.contains("://") {
            let range = NSRange(candidate.startIndex..<candidate.endIndex, in: candidate)
            if schemeLike.firstMatch(in: candidate, range: range) != nil { return nil }
            candidate = "http://" + candidate        // « serveur.com:8080/liste.m3u »
        }

        guard var comps = URLComponents(string: candidate),
              let scheme = comps.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              let host = comps.host, !host.isEmpty else { return nil }
        comps.scheme = scheme                       // forme canonique : schéma en minuscules
        guard let url = comps.url else { return nil }
        return url.absoluteString
    }

    /// `http://…` → `https://…` (même hôte / port / chemin). `nil` si le lien n'est pas en http.
    static func httpsVariant(_ link: String) -> String? {
        guard var comps = URLComponents(string: link),
              comps.scheme?.lowercased() == "http" else { return nil }
        comps.scheme = "https"
        return comps.url?.absoluteString
    }

    static func isSecure(_ link: String) -> Bool {
        URLComponents(string: link)?.scheme?.lowercased() == "https"
    }

    static func host(_ link: String) -> String? {
        guard let host = URLComponents(string: link)?.host, !host.isEmpty else { return nil }
        return host
    }

    /// `scheme://hôte[:port]` — port omis s'il est celui par défaut (80/443). **Jamais** de
    /// chemin, de query ni de `user:pass@` : c'est la seule forme affichable du lien.
    static func origin(_ link: String) -> String? {
        guard let comps = URLComponents(string: link),
              let scheme = comps.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              let host = comps.host, !host.isEmpty else { return nil }
        let shownHost = host.contains(":") ? "[\(host)]" : host      // IPv6
        var out = "\(scheme)://\(shownHost)"
        if let port = comps.port,
           !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
            out += ":\(port)"
        }
        return out
    }

    private static func containsControl(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}
