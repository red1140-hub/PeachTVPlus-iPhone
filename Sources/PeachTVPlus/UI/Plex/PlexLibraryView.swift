import SwiftUI

/// **STUB (Task 9)** — destination d'une bibliothèque. Le parcours réel (grille, tri, filtre
/// « non vus ») est livré par la Task 11 : remplacer ce fichier (même nom de type, même `init(library:)`).
struct PlexLibraryView: View {
    let library: PlexLibrary

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: library.type == .movie ? "film" : "tv")
                .font(.largeTitle).foregroundStyle(Theme.accent)
            Text(verbatim: library.title).font(.headline)
            Text("Bientôt disponible.").font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
