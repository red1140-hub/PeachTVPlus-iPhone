import SwiftUI

/// **STUB (Task 9)** — écran d'ajout/reconnexion d'un serveur. Le formulaire réel (adresse, jeton
/// masqué, consentement HTTP, plex.tv optionnel) est livré par la Task 10 : remplacer ce fichier
/// (même nom de type, `init()` sans argument ou adapter les 2 appels de `PlexServersView`).
struct PlexConnectView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "plus.circle").font(.largeTitle).foregroundStyle(Theme.accent)
            Text("Ajouter un serveur").font(.headline)
            Text("Bientôt disponible.").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
