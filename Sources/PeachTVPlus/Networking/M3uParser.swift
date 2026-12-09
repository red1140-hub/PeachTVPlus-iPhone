import Foundation
import CryptoKit

/// Une entrée de playlist M3U. `description` **masque l'URL** (jeton possible).
/// Le champ `tvg-id` (EPG) n'est pas repris : EPG M3U hors lot.
struct M3uEntry: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let name: String        // peut être vide → « Chaîne N » au mappage
    let logo: String?       // http/https seulement
    let group: String?
    let url: String         // flux http/https (SECRET potentiel)

    var description: String { "M3uEntry(name=\(name), url=***)" }
    var debugDescription: String { description }
}

/// Parseur M3U **pur** : aucune E/S, aucun log. Reprise des constantes Android
/// (60 000 entrées, 8 192 caractères par ligne, 200 pour nom/groupe).
/// Voir `docs/superpowers/specs/2026-12-09-m3u-source-portage.md §2.3`.
enum M3uParser {
    static let maxEntries = 60_000
    static let maxLine = 8_192
    static let maxText = 200

    /// Clé d'attribut=valeur entre guillemets doubles ou simples.
    private static let attributeRegex = try! NSRegularExpression(
        pattern: "([A-Za-z0-9_\\-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')")

    // MARK: Entrée

    static func parse(text: String) -> [M3uEntry] { parse(Data(text.utf8)) }

    /// Lecture itérative en une passe sur les octets UTF-8 (décodage tolérant par ligne).
    /// Une ligne géante est ignorée **sans être décodée ni allouée**.
    static func parse(_ data: Data) -> [M3uEntry] {
        var acc = Accumulator()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let n = bytes.count
            let hardLimit = maxLine * 4            // 4 octets max par caractère UTF-8
            var pos = 0
            while pos < n && acc.entries.count < maxEntries {
                var end = pos
                while end < n && bytes[end] != 10 { end += 1 }
                let length = end - pos
                if length > hardLimit {
                    // Ligne géante : un `#…` est ignoré, une « URL » invalide remet l'état à zéro.
                    if bytes[pos] == 35 { /* commentaire ignoré */ } else { acc.resetPending() }
                } else if length > 0 {
                    let slice = UnsafeBufferPointer(rebasing: bytes[pos..<end])
                    acc.handle(String(decoding: slice, as: UTF8.self))
                }
                pos = end + 1
            }
        }
        return acc.entries
    }

    // MARK: Identifiants (identiques à Android : un même flux ⇒ même id)

    /// `"m3u_" + SHA256(url) hex minuscule, 20 premiers caractères`. `url` = telle que parsée.
    static func channelId(_ url: String) -> String {
        "m3u_" + String(sha256Hex(url).prefix(20))
    }

    /// `"m3u_g_none"` si pas de groupe, sinon `"m3u_g_" + SHA256(groupe).prefix(12)`.
    static func categoryId(_ group: String?) -> String {
        guard let group else { return "m3u_g_none" }
        return "m3u_g_" + String(sha256Hex(group).prefix(12))
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Règles de nettoyage / validation (internes, testables)

    /// Retire les caractères de contrôle, `trim`, tronque à 200 **caractères** (pas d'emoji coupé).
    static func clean(_ s: String) -> String {
        let noControl = String(String.UnicodeScalarView(
            s.unicodeScalars.filter { $0.properties.generalCategory != .control }))
        let trimmed = noControl.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maxText))
    }

    /// URL de flux/logo acceptée : trim, ≤ 8 192, ni contrôle ni espace, préfixe http(s)://.
    static func httpOnly(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= maxLine else { return nil }
        for scalar in s.unicodeScalars
        where scalar.properties.generalCategory == .control || scalar.properties.isWhitespace {
            return nil
        }
        let lower = s.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return nil }
        return s
    }

    // MARK: Accumulateur

    private struct Pending {
        var name: String
        var logo: String?
        var group: String?
    }

    private struct Accumulator {
        var entries: [M3uEntry] = []
        var seen = Set<String>()
        var pending: Pending?
        var extGroup: String?

        mutating func resetPending() { pending = nil; extGroup = nil }

        mutating func handle(_ rawLine: String) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("\u{FEFF}") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !line.isEmpty else { return }

            if line.hasPrefix("#") {
                if line.count > M3uParser.maxLine { line = String(line.prefix(M3uParser.maxLine)) }
                if Self.hasPrefixCI(line, "#EXTM3U") { return }
                if Self.hasPrefixCI(line, "#EXTINF") { pending = Self.parseExtInf(line); return }
                if Self.hasPrefixCI(line, "#EXTGRP") {
                    if let colon = line.firstIndex(of: ":") {
                        let g = M3uParser.clean(String(line[line.index(after: colon)...]))
                        extGroup = g.isEmpty ? nil : g
                    }
                    return
                }
                return      // #EXTVLCOPT, commentaires…
            }

            // Ligne d'URL de flux : dans tous les cas l'état en attente est consommé.
            defer { resetPending() }
            guard entries.count < M3uParser.maxEntries,
                  let url = M3uParser.httpOnly(line),
                  seen.insert(url).inserted else { return }
            entries.append(M3uEntry(name: pending?.name ?? "",
                                    logo: pending?.logo,
                                    group: pending?.group ?? extGroup,
                                    url: url))
        }

        private static func hasPrefixCI(_ s: String, _ prefix: String) -> Bool {
            s.range(of: prefix, options: [.caseInsensitive, .anchored]) != nil
        }

        /// `#EXTINF:-1 attr="v" attr2='v2',Libellé` — 1re virgule HORS guillemets = séparateur.
        private static func parseExtInf(_ line: String) -> Pending {
            let body: Substring
            if let colon = line.firstIndex(of: ":") { body = line[line.index(after: colon)...] } else { body = "" }

            var attrs = body
            var label: Substring = ""
            var quote: Character?
            var idx = body.startIndex
            while idx < body.endIndex {
                let ch = body[idx]
                if let q = quote {
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == "," {
                    attrs = body[..<idx]
                    label = body[body.index(after: idx)...]
                    break
                }
                idx = body.index(after: idx)
            }

            var values: [String: String] = [:]
            let attrString = String(attrs)
            let ns = NSRange(attrString.startIndex..<attrString.endIndex, in: attrString)
            M3uParser.attributeRegex.enumerateMatches(in: attrString, range: ns) { match, _, _ in
                guard let match, let keyRange = Range(match.range(at: 1), in: attrString) else { return }
                let key = attrString[keyRange].lowercased()
                guard values[key] == nil else { return }          // 1re occurrence gagne
                for g in 2...3 {
                    if let r = Range(match.range(at: g), in: attrString) {
                        values[key] = String(attrString[r]); return
                    }
                }
            }

            let tvgName = M3uParser.clean(values["tvg-name"] ?? "")
            let name = tvgName.isEmpty ? M3uParser.clean(String(label)) : tvgName
            let logo = values["tvg-logo"].flatMap { M3uParser.httpOnly($0) }
            let groupClean = M3uParser.clean(values["group-title"] ?? "")
            return Pending(name: name, logo: logo, group: groupClean.isEmpty ? nil : groupClean)
        }
    }
}

// MARK: - Mappage vers le catalogue

/// Résultat du mappage d'une playlist M3U vers le modèle catalogue (Direct seulement).
struct M3uCatalog: Sendable {
    let categories: [Category]
    let channels: [LiveChannel]
    /// `channelId → URL de flux` : alimente `M3uStreamTable` (EN MÉMOIRE seulement).
    let urls: [String: String]
}

enum M3uMapping {
    static let uncategorizedName = "Sans catégorie"

    static func map(_ entries: [M3uEntry]) -> M3uCatalog {
        var categories: [Category] = []
        var seenCategories = Set<String>()
        var channels: [LiveChannel] = []
        channels.reserveCapacity(entries.count)
        var urls: [String: String] = [:]
        urls.reserveCapacity(entries.count)

        for (index, entry) in entries.enumerated() {
            let categoryId = M3uParser.categoryId(entry.group)
            if seenCategories.insert(categoryId).inserted {
                categories.append(Category(id: categoryId,
                                           name: entry.group ?? uncategorizedName,
                                           contentType: .live))
            }
            let id = M3uParser.channelId(entry.url)
            guard urls[id] == nil else { continue }
            urls[id] = entry.url
            channels.append(LiveChannel(id: id,
                                        name: entry.name.isEmpty ? "Chaîne \(index + 1)" : entry.name,
                                        iconURL: entry.logo,
                                        categoryId: categoryId,
                                        epgChannelId: nil,
                                        hasArchive: false))
        }
        return M3uCatalog(categories: categories, channels: channels, urls: urls)
    }
}
