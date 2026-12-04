import SwiftUI

/// **STUB (Task 11)** — fiche série. La fiche réelle (saisons, épisodes, reprise) est livrée par la
/// Task 13 : remplacer ce fichier (même nom de type ; l'`init` sera enrichi et l'appel dans
/// `PlexLibraryView.cell` adapté).
struct PlexSeriesDetailView: View {
    let item: PlexItem

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "tv").font(.largeTitle).foregroundStyle(Theme.accent)
            Text(verbatim: item.title).font(.headline).multilineTextAlignment(.center)
            Text("Bientôt disponible.").font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}
