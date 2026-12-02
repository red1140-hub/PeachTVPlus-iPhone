import SwiftUI

/// Écran de connexion : saisie serveur / utilisateur / mot de passe, avec garde-fou HTTP
/// (demande de consentement si serveur non sécurisé). Utilisé au premier lancement et pour
/// ajouter une liste depuis les Réglages.
struct LoginView: View {

    @ObservedObject var session: SessionViewModel
    /// Rappel optionnel (fermeture quand présenté en feuille depuis les Réglages).
    var onDone: (() -> Void)? = nil

    @State private var server = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        NavStack {
            Form {
                Section {
                    Image("Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 128, height: 128)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .accessibilityLabel("Logo PeachTV+")
                }
                .listRowBackground(Color.clear)

                Section {
                    TextField("Adresse du serveur", text: $server)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Nom d'utilisateur", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Mot de passe", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("Abonnement Xtream Codes")
                } footer: {
                    Text("L'adresse peut être saisie comme « serveur.com:8080 ». HTTPS recommandé.")
                }

                if let error = session.errorMessage {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            Spacer()
                            if session.isWorking { ProgressView() } else { Text("Se connecter").bold() }
                            Spacer()
                        }
                    }
                    .disabled(session.isWorking || server.isEmpty || username.isEmpty)
                }
            }
            .navigationTitle("PeachTV+")
            .tint(Theme.accent)
            .toolbar {
                // Le `if` au niveau ToolbarContent (ToolbarContentBuilder.buildIf) est iOS 16+.
                // On garde un seul ToolbarItem et on conditionne son contenu (ViewBuilder, iOS 13+).
                ToolbarItem(placement: .cancellationAction) {
                    if onDone != nil {
                        Button("Fermer") { onDone?() }
                    }
                }
            }
            .alert("Serveur non sécurisé",
                   isPresented: Binding(get: { session.pendingCleartextHost != nil },
                                        set: { if !$0 { session.pendingCleartextHost = nil } })) {
                Button("Annuler", role: .cancel) { session.pendingCleartextHost = nil }
                Button("Autoriser le HTTP") {
                    session.pendingCleartextHost = nil
                    Task { await submit(allowCleartext: true) }
                }
            } message: {
                Text("Ce serveur utilise une connexion HTTP non chiffrée. Vos identifiants seront envoyés en clair. Continuer ?")
            }
        }
    }

    private func submit(allowCleartext: Bool = false) async {
        let ok = await session.login(server: server, username: username,
                                     password: password, allowCleartext: allowCleartext)
        if ok { onDone?() }
    }
}
