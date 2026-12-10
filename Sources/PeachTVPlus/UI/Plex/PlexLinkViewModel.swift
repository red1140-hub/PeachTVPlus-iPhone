import Foundation

/// État de l'écran « Se connecter avec Plex ». Ne contient JAMAIS le jeton (il part directement vers
/// `onToken`) : seulement le code public à saisir sur plex.tv/link.
enum PlexPinLinkState: Equatable {
    case idle
    case requesting
    case waiting(code: String)
    case linked
    case failed(String)
}

/// Pilote la liaison par PIN. Annulable : `cancel()` (ou fermeture de l'écran) annule la `Task` et
/// donc toute requête de sondage en cours ; plus aucune requête ensuite.
@MainActor
final class PlexLinkViewModel: ObservableObject {
    @Published private(set) var state: PlexPinLinkState = .idle

    private let client: PlexLinkClient
    private let onToken: @MainActor (String) async -> Void
    private let interval: Duration
    private let timeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?

    init(client: PlexLinkClient,
         interval: Duration = PlexLinkPoller.defaultInterval,
         timeout: Duration = PlexLinkPoller.defaultTimeout,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         onToken: @escaping @MainActor (String) async -> Void) {
        self.client = client
        self.interval = interval
        self.timeout = timeout
        self.sleep = sleep
        self.onToken = onToken
    }

    var isActive: Bool {
        switch state {
        case .requesting, .waiting: return true
        case .idle, .linked, .failed: return false
        }
    }

    /// Démarre (ou relance) la liaison. Un seul sondage à la fois.
    func start() {
        task?.cancel()
        generation += 1
        let gen = generation
        state = .requesting
        task = Task { [weak self] in await self?.run(generation: gen) }
    }

    /// Annule proprement : plus de requête, état revient à `idle` (sauf `linked`/`failed` conservés).
    func cancel() {
        task?.cancel()
        task = nil
        generation += 1            // une tâche annulée en retard n'écrira plus l'état
        if isActive { state = .idle }
    }

    /// Exposé pour les tests : attend la fin de la liaison en cours.
    func waitUntilFinished() async {
        await task?.value
    }

    /// Identifie la tentative courante : une tâche périmée (annulée/relancée) n'écrit jamais l'état.
    private var generation = 0

    private func run(generation gen: Int) async {
        func current() -> Bool { gen == generation && !Task.isCancelled }
        do {
            let pin = try await client.createPin()
            guard current() else { return }
            state = .waiting(code: pin.code)
            let token = try await PlexLinkPoller.poll(client: client, pinId: pin.id,
                                                      interval: interval, timeout: timeout, sleep: sleep)
            guard current() else { return }
            state = .linked
            await onToken(token)
        } catch is CancellationError {
            return                         // cancel()/start() gèrent l'état
        } catch let error as PlexLinkError {
            guard current() else { return }
            state = .failed(error.frenchMessage)
        } catch {
            guard current() else { return }
            state = .failed(PlexLinkError.network.frenchMessage)
        }
    }
}
