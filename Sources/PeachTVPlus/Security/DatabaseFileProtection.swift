import Foundation

/// Classe de **protection de données** du fichier `catalogue.sqlite` (audit M1).
///
/// Pourquoi : la table `downloads` persiste `resumeData` pendant les pauses ; ce blob peut embarquer
/// la requête d'origine (donc le `X-Plex-Token` en query pour Plex) et la base contient aussi des
/// données Xtream. Ces secrets ne doivent pas subsister **lisibles au repos** appareil verrouillé.
///
/// Choix : `completeUntilFirstUserAuthentication` (et **pas** `.complete`) — la session de
/// téléchargement **background** doit pouvoir écrire écran verrouillé après le 1er déverrouillage ;
/// c'est cohérent avec le Keychain en `AfterFirstUnlockThisDeviceOnly`. Avant le 1er déverrouillage
/// (redémarrage), le fichier est illisible.
///
/// Écarté : porter le jeton par l'en-tête au lieu de la query — `resumeData` embarque aussi les
/// en-têtes de la requête d'origine, donc aucun gain réel pour un refactor du pipeline.
enum DatabaseFileProtection {

    static let level: FileProtectionType = .completeUntilFirstUserAuthentication

    /// Fichier SQLite + compagnons (`-wal`, `-shm`, `-journal`) éventuellement créés à l'exécution.
    static func companionPaths(of path: String) -> [String] {
        [path, path + "-wal", path + "-shm", path + "-journal"]
    }

    /// À appeler **avant** l'ouverture : crée un fichier vide déjà protégé s'il n'existe pas (un
    /// fichier vide est une base SQLite valide), pour qu'aucune donnée ne soit écrite sans classe.
    /// Best-effort et idempotent : n'échoue jamais.
    static func prepare(path: String, fileManager: FileManager = .default) {
        guard !fileManager.fileExists(atPath: path) else { return }
        if !fileManager.createFile(atPath: path, contents: nil, attributes: [.protectionKey: level]) {
            _ = fileManager.createFile(atPath: path, contents: nil, attributes: nil)
        }
    }

    /// À appeler **après** ouverture/migration : (ré)applique la classe au fichier et à ses
    /// compagnons existants (couvre aussi une base créée par une version antérieure).
    /// Idempotent, best-effort. Renvoie le nombre de fichiers où l'attribut a été posé.
    @discardableResult
    static func apply(toDatabaseAt path: String, fileManager: FileManager = .default) -> Int {
        var applied = 0
        for candidate in companionPaths(of: path) where fileManager.fileExists(atPath: candidate) {
            do {
                try fileManager.setAttributes([.protectionKey: level], ofItemAtPath: candidate)
                applied += 1
            } catch {
                RedactingLogger.error("Protection de données non appliquée au cache")
            }
        }
        return applied
    }
}
