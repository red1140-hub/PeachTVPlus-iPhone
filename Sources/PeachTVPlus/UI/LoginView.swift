import SwiftUI

/// Écran de connexion : saisie serveur / utilisateur / mot de passe, avec garde-fou HTTP
/// (demande de consentement si serveur non sécurisé). Utilisé au premier lancement et pour
/// ajouter une liste depuis les Réglages.
struct LoginView: View {

    @ObservedObject var session: SessionViewModel
    /// Rappel optionnel (fermeture quand présenté en feuille depuis les Réglages).
    var onDone: (() -> Void)? = nil

    /// Type de source à l'ajout (Xtream par défaut). Les saisies de chaque mode sont conservées
    /// quand on bascule.
    private enum Mode: Hashable { case xtream, m3u }

    @State private var mode: Mode = .xtream
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    /// Lien M3U : SECRET (jeton possible). Vidé au succès ; jamais affiché ailleurs.
    @State private var m3uLink = ""
    /// Masque la saisie (lien M3U / identifiants) dans l'aperçu du sélecteur d'apps.
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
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
                    Picker("Type de liste", selection: $mode) {
                        Text("Xtream").tag(Mode.xtream)
                        Text("M3U (lien)").tag(Mode.m3u)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Type de liste de lecture")
                }
                .listRowBackground(Color.clear)

                if mode == .xtream {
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
                } else {
                    Section {
                        TextField("Lien de la playlist M3U (http:// ou https://)", text: $m3uLink)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                    } header: {
                        Text("Playlist M3U")
                    } footer: {
                        Text("Seules les chaînes Direct sont chargées ; films et séries ne sont pas disponibles.")
                    }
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
                    .disabled(session.isWorking || submitDisabled)
                }
            }
            .navigationTitle("PeachTV+")
            .tint(Theme.accent)
            .overlay {
                if scenePhase != .active {
                    Color.black.ignoresSafeArea()      // aperçu du sélecteur d'apps : rien de sensible
                }
            }
            .toolbar {
                if onDone != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Fermer") { onDone?() }
                    }
                }
            }
            .alert("Playlist non sécurisée",
                   isPresented: Binding(get: { session.pendingM3uCleartextHost != nil },
                                        set: { if !$0 { session.pendingM3uCleartextHost = nil } })) {
                Button("Annuler", role: .cancel) { session.pendingM3uCleartextHost = nil }
                Button("Autoriser le HTTP") {
                    session.pendingM3uCleartextHost = nil
                    Task { await submit(allowCleartext: true) }
                }
            } message: {
                Text("Cette playlist ne semble pas accessible en HTTPS. En continuant, le lien (qui peut contenir un jeton ou des identifiants) sera envoyé en clair (HTTP) sur ce réseau. Continuer quand même ?")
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

    private var submitDisabled: Bool {
        switch mode {
        case .xtream: return server.isEmpty || username.isEmpty
        case .m3u:    return m3uLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func submit(allowCleartext: Bool = false) async {
        switch mode {
        case .xtream:
            let ok = await session.login(server: server, username: username,
                                         password: password, allowCleartext: allowCleartext)
            if ok { onDone?() }
        case .m3u:
            let ok = await session.addM3u(link: m3uLink, allowCleartext: allowCleartext)
            if ok {
                m3uLink = ""        // le lien n'existe plus qu'au Keychain
                onDone?()
            }
        }
    }
}
