import SwiftUI
import UIKit

#if canImport(GoogleCast)
import GoogleCast

/// Bouton **Google Cast** : enveloppe `GCKUICastButton` (ouvre le sélecteur d'appareils Cast et
/// reflète l'état de connexion). Miroir de `AirPlayButton`. AirPlay reste la voie native Apple.
struct CastButton: UIViewRepresentable {
    var tint: UIColor = .white

    func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        button.tintColor = tint
        button.backgroundColor = .clear
        return button
    }

    func updateUIView(_ uiView: GCKUICastButton, context: Context) {}
}

#else

/// Repli : aucun bouton quand GoogleCast n'est pas disponible.
struct CastButton: View {
    var tint: UIColor = .white
    var body: some View { EmptyView() }
}

#endif
