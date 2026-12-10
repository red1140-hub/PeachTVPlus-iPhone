import Foundation

/// Dates de naissance / décès d'une personne (service de métadonnées Plex). Tout est calculé et formaté
/// en **UTC** : `yyyy-MM-dd` lu en fuseau local afficherait la veille au Québec (UTC−5).
enum PlexPersonDates {
    static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return c
    }()

    /// Exactement `yyyy-MM-dd` (les 10 premiers caractères, p. ex. un horodatage ISO est toléré), date
    /// calendaire réelle (pas de 31 février). Sinon `nil`. Renvoie minuit UTC.
    static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let head = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(10))
        guard head.count == 10, head[4] == "-", head[7] == "-" else { return nil }
        func digits(_ r: Range<Int>) -> Int? {
            let slice = head[r]
            guard slice.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(String(slice))
        }
        guard let y = digits(0..<4), let m = digits(5..<7), let d = digits(8..<10), y >= 1 else { return nil }
        let comps = DateComponents(calendar: utc, timeZone: utc.timeZone, year: y, month: m, day: d)
        guard let date = utc.date(from: comps) else { return nil }
        let back = utc.dateComponents([.year, .month, .day], from: date)
        guard back.year == y, back.month == m, back.day == d else { return nil }
        return date
    }

    /// Âge révolu en années à la date `at` (UTC). `nil` si incohérent (négatif ou > 150).
    static func age(born: Date, at: Date) -> Int? {
        guard at >= born, let years = utc.dateComponents([.year], from: born, to: at).year,
              (0...150).contains(years) else { return nil }
        return years
    }

    /// « 3 avril 1960 », en UTC.
    static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "fr_FR")
        f.calendar = utc
        f.timeZone = utc.timeZone
        f.dateStyle = .long
        f.timeStyle = .none
        return f.string(from: date)
    }

    /// Ligne « Né(e) le … (N ans) » / « Décédé(e) le … (à N ans) » ; `nil` si aucune date.
    static func line(birthday: Date?, deathday: Date?, now: Date = Date()) -> String? {
        if let death = deathday {
            let when = format(death)
            if let birth = birthday, let years = age(born: birth, at: death) {
                return String(localized: "Décédé(e) le \(when) (à \(years) ans)")
            }
            return String(localized: "Décédé(e) le \(when)")
        }
        if let birth = birthday {
            let when = format(birth)
            if let years = age(born: birth, at: now) {
                return String(localized: "Né(e) le \(when) (\(years) ans)")
            }
            return String(localized: "Né(e) le \(when)")
        }
        return nil
    }
}
