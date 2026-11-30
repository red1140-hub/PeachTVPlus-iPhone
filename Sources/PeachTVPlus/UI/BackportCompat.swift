import SwiftUI

// Rétro-portage iOS 15 — PeachTV+ vise iOS 15.0+ (voir project.yml).
// Ce fichier regroupe les équivalents des API SwiftUI apparues en iOS 16/17 que l'app
// utilisait. Sur iOS 16/17+, on garde le comportement natif ; sur iOS 15, un repli fidèle.
// But : un SEUL endroit à maintenir, les écrans restent écrits de façon idiomatique.

// MARK: - Navigation (NavigationStack → NavigationView en repli)

/// Conteneur de navigation compatible iOS 15.
/// iOS 16+ : `NavigationStack` (comportement moderne).
/// iOS 15  : `NavigationView` forcé en style « pile » (`.stack`) — sans ça, l'iPad bascule en
/// double colonne, non voulu ici (les écrans sont pleine page). L'app n'utilise aucune
/// navigation par valeur (`navigationDestination`), donc ce simple conteneur suffit ; les
/// `NavigationLink(destination:)` classiques fonctionnent sur les deux systèmes.
struct NavStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16, *) {
            NavigationStack { content }
        } else {
            NavigationView { content }
                .navigationViewStyle(.stack)
        }
    }
}

// MARK: - Modificateurs de vue rétro-portés

extension View {
    /// `.toolbar(.hidden, for: .navigationBar)` (iOS 16) → `.navigationBarHidden(true)` en iOS 15.
    @ViewBuilder
    func navBarHidden() -> some View {
        if #available(iOS 16, *) {
            self.toolbar(.hidden, for: .navigationBar)
        } else {
            self.navigationBarHidden(true)
        }
    }

    /// `.scrollContentBackground(.hidden)` (iOS 16). En iOS 15, pas d'équivalent public : no-op.
    /// Les appels sont déjà adossés à un `.background(Color.black)` + mode sombre forcé, donc le
    /// fond de liste système (quasi noir en sombre) reste acceptable.
    @ViewBuilder
    func hideScrollBackground() -> some View {
        if #available(iOS 16, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    /// `.presentationDetents([.medium])` (iOS 16). En iOS 15, la feuille s'affiche pleine hauteur.
    @ViewBuilder
    func mediumDetent() -> some View {
        if #available(iOS 16, *) {
            self.presentationDetents([.medium])
        } else {
            self
        }
    }

    /// `.presentationDetents([.medium, .large])` (iOS 16). En iOS 15, feuille pleine hauteur.
    @ViewBuilder
    func mediumLargeDetents() -> some View {
        if #available(iOS 16, *) {
            self.presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}

// MARK: - ContentUnavailableView (iOS 17) rétro-porté

/// Remplace `SwiftUI.ContentUnavailableView` (iOS 17) par une implémentation maison disponible
/// dès iOS 15. Déclaré dans ce module, ce type masque celui de SwiftUI pour tous les appels de
/// l'app (la déclaration locale l'emporte sur le symbole importé — pas d'ambiguïté). On reproduit
/// les trois formes réellement utilisées : titre/image/description, fermetures
/// label/description/actions, et le raccourci statique `.search(text:)`.
struct ContentUnavailableView: View {
    private let label: AnyView
    private let description: AnyView?
    private let actions: AnyView?

    /// Forme « titre + symbole SF + description ».
    init(_ title: String, systemImage: String, description: Text? = nil) {
        self.label = AnyView(Label(title, systemImage: systemImage))
        self.description = description.map { AnyView($0) }
        self.actions = nil
    }

    /// Forme à fermetures : un libellé, une description, des actions.
    init<L: View, D: View, A: View>(
        @ViewBuilder label: () -> L,
        @ViewBuilder description: () -> D,
        @ViewBuilder actions: () -> A
    ) {
        self.label = AnyView(label())
        self.description = AnyView(description())
        self.actions = AnyView(actions())
    }

    /// Équivalent de `ContentUnavailableView.search(text:)`.
    static func search(text: String) -> ContentUnavailableView {
        ContentUnavailableView("Aucun résultat",
                               systemImage: "magnifyingglass",
                               description: Text("Aucun résultat pour « \(text) »."))
    }

    var body: some View {
        VStack(spacing: 12) {
            label
                .labelStyle(CenteredIconLabelStyle())
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
            if let description {
                description
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let actions {
                actions.padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

/// Symbole SF agrandi au-dessus du titre, pour imiter l'allure de `ContentUnavailableView`.
private struct CenteredIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 10) {
            configuration.icon
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            configuration.title
        }
    }
}
