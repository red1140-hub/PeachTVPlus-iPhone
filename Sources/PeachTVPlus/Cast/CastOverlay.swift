import SwiftUI

/// Surimpression **minimale** affichée par `PlayerView` quand une session Cast est active :
/// « Diffusion sur <appareil> » + lecture/pause + arrêt. Lit l'état du `CastManager` ; compilée
/// dans les deux branches (la version sans GoogleCast n'est simplement jamais affichée).
/// Carte de largeur bornée → même rendu correct sur iPhone (compact) et iPad (regular).
struct CastOverlay: View {
    @ObservedObject var cast: CastManager

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "tv.and.mediabox")
                .font(.largeTitle)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)

            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            HStack(spacing: 28) {
                Button { cast.togglePlayPause() } label: {
                    Image(systemName: cast.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel(cast.isPlaying ? "Pause" : "Lecture")

                Button { cast.disconnect() } label: {
                    Image(systemName: "stop.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                }
                .accessibilityLabel("Arrêter la diffusion")
            }
        }
        .padding(24)
        .frame(maxWidth: 360)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 20))
        .padding()
    }

    private var title: String {
        if let name = cast.deviceName, !name.isEmpty {
            return String(localized: "Diffusion sur \(name)")
        }
        return String(localized: "Diffusion en cours")
    }
}
