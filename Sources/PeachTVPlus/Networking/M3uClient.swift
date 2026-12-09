import Foundation

/// Erreurs du chemin M3U. **Aucune valeur associée ne porte une URL** : la description d'un
/// `URLError`/`NSError` contient l'URL (`NSURLErrorFailingURLStringErrorKey`) — on convertit donc
/// TOUJOURS en un de ces cas à la frontière du client, et on ne journalise jamais l'erreur brute.
enum M3uError: Error, Equatable, Sendable {
    case invalidLink
    case schemeNotAllowed
    /// Lien `http://` sans consentement pour son hôte (ceinture : vérifié aussi ici).
    case cleartextNotConsented
    case http(Int)
    case network
    case tooLarge
    case timeout
    case emptyPlaylist
    case channelNotFound

    /// Message FR court et sûr (aucun secret, aucune URL).
    var frenchMessage: String {
        switch self {
        case .invalidLink, .schemeNotAllowed:
            return String(localized: "Lien invalide : entrez une adresse http:// ou https://.")
        case .cleartextNotConsented:
            return String(localized: "Connexion HTTP non autorisée pour cet hôte.")
        case .http, .network, .timeout:
            return String(localized: "Impossible de télécharger cette playlist. Vérifiez le lien et votre connexion.")
        case .tooLarge:
            return String(localized: "Playlist trop volumineuse.")
        case .emptyPlaylist:
            return String(localized: "Ce lien ne contient aucune chaîne lisible (playlist M3U vide ou invalide).")
        case .channelNotFound:
            return String(localized: "Cette chaîne n'est plus dans la playlist.")
        }
    }
}

/// Politique de redirection M3U (pure, testable). **Ne pas réutiliser `PlexRedirectGuard`**
/// (il interdit tout changement d'hôte ; les fournisseurs M3U redirigent vers un CDN).
enum M3uRedirectPolicy {
    /// - https → http : **refusé** (downgrade).
    /// - schéma hors {http, https} ou sans hôte : refusé.
    /// - → https (autre hôte compris) : autorisé.
    /// - → http : seulement si l'hôte cible a le consentement HTTP.
    static func allows(from: URL, to: URL, consent: (String) -> Bool) -> Bool {
        guard let toScheme = to.scheme?.lowercased(), URLGuard.allowedSchemes.contains(toScheme),
              let toHost = to.host, !toHost.isEmpty else { return false }
        let fromScheme = from.scheme?.lowercased()
        if toScheme == "https" { return true }
        // toScheme == "http"
        if fromScheme == "https" { return false }
        return consent(toHost)
    }
}

/// Abstraction du téléchargement de playlist (faux injectables dans les tests).
protocol M3uFetching: Sendable {
    func fetch(link: String) async throws -> [M3uEntry]
}

/// Télécharge et parse une playlist M3U. Session **dédiée** (jamais `URLSession.shared`) :
/// éphémère, sans cache ni cookies, sans journalisation réseau, plafond 64 Mio + 90 s,
/// aucun `didReceive challenge` (pas de TrustAll). Téléchargement et parsing **hors du main actor**.
final class M3uClient: M3uFetching, @unchecked Sendable {
    static let maxBytes = 64 * 1024 * 1024        // 67 108 864 octets
    static let requestTimeout: TimeInterval = 30
    static let resourceTimeout: TimeInterval = 90

    private let consent: CleartextConsent
    private let maxBytes: Int
    private let protocolClasses: [AnyClass]?      // tests uniquement (URLProtocol factice)

    init(consent: CleartextConsent, maxBytes: Int = M3uClient.maxBytes, protocolClasses: [AnyClass]? = nil) {
        self.consent = consent
        self.maxBytes = maxBytes
        self.protocolClasses = protocolClasses
    }

    func fetch(link: String) async throws -> [M3uEntry] {
        guard let url = URL(string: link) else { throw M3uError.invalidLink }
        guard URLGuard.isPlayable(url) else { throw M3uError.schemeNotAllowed }
        // Ceinture : ATS est ouvert (NSAllowsArbitraryLoads), le blocage du clair est ICI.
        guard consent.maySendCredentials(to: url) else { throw M3uError.cleartextNotConsented }

        let data = try await download(url)
        try Task.checkCancellation()
        let entries = await Task.detached(priority: .userInitiated) { M3uParser.parse(data) }.value
        try Task.checkCancellation()
        guard !entries.isEmpty else { throw M3uError.emptyPlaylist }
        return entries
    }

    private func download(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = Self.requestTimeout
        config.timeoutIntervalForResource = Self.resourceTimeout
        if let protocolClasses { config.protocolClasses = protocolClasses }

        let consent = self.consent
        let delegate = M3uDownload(maxBytes: maxBytes, consent: { consent.hasConsented(host: $0) })
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }     // casse le cycle session ↔ délégué

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.requestTimeout)
        request.httpShouldHandleCookies = false
        let task = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                delegate.begin(task: task, continuation: cont)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

/// Délégué d'UN téléchargement : plafond d'octets (comptés après décompression), statut 2xx,
/// politique de redirection. Les callbacks arrivent sur la file sérielle de la session ;
/// `cancel()` peut venir d'un autre thread → tout l'état est sous verrou.
private final class M3uDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let consent: (String) -> Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var failure: M3uError?
    private var cancelled = false
    private var continuation: CheckedContinuation<Data, Error>?
    private var task: URLSessionTask?

    init(maxBytes: Int, consent: @escaping (String) -> Bool) {
        self.maxBytes = maxBytes
        self.consent = consent
    }

    func begin(task: URLSessionTask, continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }

    private func fail(_ error: M3uError, cancelling task: URLSessionTask) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
        task.cancel()
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = response.url, let to = request.url,
              M3uRedirectPolicy.allows(from: from, to: to, consent: consent) else {
            let scheme = request.url?.scheme?.lowercased() ?? ""
            fail(URLGuard.allowedSchemes.contains(scheme) ? .network : .schemeNotAllowed, cancelling: task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let f = failure
        let wasCancelled = cancelled
        let data = buffer
        lock.unlock()

        if let f { finish(.failure(f)); return }
        if wasCancelled { finish(.failure(CancellationError())); return }
        if let urlError = error as? URLError {          // JAMAIS propagé : sa description contient l'URL
            switch urlError.code {
            case .timedOut:  finish(.failure(M3uError.timeout))
            case .cancelled: finish(.failure(CancellationError()))
            default:         finish(.failure(M3uError.network))
            }
            return
        }
        if error != nil { finish(.failure(M3uError.network)); return }
        finish(.success(data))
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            fail(.http(http.statusCode), cancelling: dataTask)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            fail(.tooLarge, cancelling: dataTask)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let overflow = buffer.count + data.count > maxBytes
        if !overflow { buffer.append(data) }
        lock.unlock()
        if overflow { fail(.tooLarge, cancelling: dataTask) }
    }
}
