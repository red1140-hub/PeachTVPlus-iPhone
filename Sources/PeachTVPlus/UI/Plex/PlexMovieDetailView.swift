import SwiftUI

/// **STUB (Task 11)** — fiche film. La fiche réelle (méta, Reprendre/Lire, distribution cliquable)
/// est livrée par la Task 12 : remplacer ce fichier (même nom de type ; l'`init` sera enrichi
/// — source/container — et l'appel dans `PlexLibraryView.cell` adapté).
struct PlexMovieDetailView: View {
    let item: PlexItem

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "film").font(.largeTitle).foregroundStyle(Theme.accent)
            Text(verbatim: item.title).font(.headline).multilineTextAlignment(.center)
            Text("Bientôt disponible.").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
