import Foundation
import os

/// Journalisation qui **masque systématiquement** les secrets avant toute sortie.
///
/// Masque les paramètres `username=`/`password=`/`X-Plex-Token=` d'une query ET les segments
/// identifiants d'une URL de flux (`/live/{user}/{pass}/`, idem `movie`/`series`/
/// `timeshift`). **Aucune URL brute ne doit jamais atteindre un logger** — une règle
/// CI `grep` fait échouer la build si un `print(...)` contient une URL/secret
/// (voir `.github/workflows/ci.yml`).
enum RedactingLogger {
    private static let logger = Logger(subsystem: "com.peachtvplus.app", category: "net")

    /// Remplace tout secret par `***` dans une chaîne arbitraire (query + path).
    static func redact(_ input: String) -> String {
        var out = input

        // 1) Paramètres de query : username=… / password=… (jusqu'au prochain & ou fin).
        out = replace(in: out, pattern: "(?i)(username=)[^&\\s]+", template: "$1***")
        out = replace(in: out, pattern: "(?i)(password=)[^&\\s]+", template: "$1***")

        // 1b) Jeton Plex en query : X-Plex-Token=… (insensible à la casse).
        out = replace(in: out, pattern: "(?i)(X-Plex-Token=)[^&\\s]+", template: "$1***")
        // 1c) Jeton Plex sous forme d'EN-TÊTE : « X-Plex-Token: … » (ou « = »).
        out = replace(in: out, pattern: "(?i)(X-Plex-Token\\s*[:=]\\s*)[^&\\s]+", template: "$1***")

        // 2) Segments de path : /live|movie|series|timeshift/USER/PASS/ → masque USER et PASS.
        out = replace(
            in: out,
            pattern: "(?i)(/(?:live|movie|series|timeshift)/)[^/\\s]+/[^/\\s]+(?=/|$)",
            template: "$1***/***"
        )
        return out
    }

    /// Filet **M3U** : masque TOUTE URL `http(s)://…` (lien de playlist, flux, logo, `url-tvg`) en
    /// `***` — une URL M3U arbitraire (`…/get.php?token=XYZ`, `…/playlist/AbCdEf.m3u`) n'est pas
    /// couverte par les motifs de `redact` (username/password/jeton Plex/segments Xtream).
    /// Séparée de `redact` pour ne pas masquer les hôtes dans les autres journaux.
    static func redactURLs(_ input: String) -> String {
        replace(in: redact(input), pattern: "(?i)\\b[a-z][a-z0-9+.-]*://\\S+", template: "***")
    }

    /// Erreur du chemin **M3U** : passe TOUJOURS par `redactURLs`. Ne jamais y passer un lien M3U
    /// à dessein (journaliser un type d'erreur / un code HTTP / un nombre d'entrées).
    static func m3uError(_ message: @autoclosure () -> String) {
        let text = redactURLs(message())
        logger.error("\(text, privacy: .public)")
    }

    static func debug(_ message: @autoclosure () -> String) {
        #if DEBUG
        // Évaluer l'autoclosure non-échappante AVANT l'interpolation os.Logger (qui est
        // échappante sous Xcode 26) : on ne capture qu'une String, pas le paramètre.
        let text = redact(message())
        logger.debug("\(text, privacy: .public)")
        #endif
    }

    static func error(_ message: @autoclosure () -> String) {
        let text = redact(message())
        logger.error("\(text, privacy: .public)")
    }

    private static func replace(in input: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }
}
