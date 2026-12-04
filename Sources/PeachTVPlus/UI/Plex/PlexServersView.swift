import SwiftUI

/// **STUB (Task 8)** — destination du bouton « Bibliothèques » de l'accueil Plex. L'écran réel
/// (liste des serveurs, bascule, bibliothèques, ajout) est livré par la Task 9 : remplacer ce corps.
struct PlexServersView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack").font(.largeTitle).foregroundStyle(Theme.accent)
            Text("Serveurs et bibliothèques").font(.headline)
            Text("Bientôt disponible.").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
