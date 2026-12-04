# Module Plex — Plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ajouter à PeachTV+ iOS un module Plex complet — point d'entrée (5ᵉ sous-onglet), accueil à hubs, multi-serveurs (serveur + jeton, plex.tv optionnel), fiches film/série avec acteurs cliquables, recherche globale, et téléchargement hors-ligne — en réutilisant lecture et téléchargement existants.

**Architecture :** Une couche réseau Plex dédiée (DTOs tolérants + `PlexAPI` async/await + `PlexURLBuilder`), des **modèles Plex riches** (le `MediaProvider` à plat ne suffit pas ; seule la **lecture** reste agnostique), un `PlexCredentialStore` Keychain, un `PlexProvider` qui orchestre, puis les écrans SwiftUI (ObservableObject). Catalogue **en direct** (pas de miroir GRDB) ; hors-ligne = contenu téléchargé seulement.

**Tech Stack :** Swift 5.10, SwiftUI (ObservableObject/@StateObject), `URLSession`+`Codable`, GRDB (existant, pour les téléchargements), `VideoEngine` (AVPlayer/VLC), Keychain (`Security`), XcodeGen, build **Codemagic**.

**Spec :** `docs/superpowers/specs/2026-12-04-plex-interface-design.md`

## Global Constraints

- **Cible iOS 17.0+**, **Swift 5.10**. SwiftUI en **`ObservableObject`/`@StateObject`** — **ne pas** migrer en `@Observable`.
- **Build = Codemagic, AUCUN Mac.** Ne jamais écrire « ça compile »/« c'est vert » → **« à valider par la CI »**. Les tests unitaires tournent sur le workflow `build-test` (simulateur).
- **Langue UI : français exclusivement.** **Mode sombre OLED forcé**, palette néon (via `Theme.accent`).
- **Règles de sécurité CI (grep, échec du build si violées)** : pas de `TrustAll`/`serverTrust`/`allowsAnyHTTPSCertificate` ; **aucune URL/secret loguée** (passer par `RedactingLogger`, jamais `print` d'URL/`player_api`/identifiants) ; **aucun identifiant en `UserDefaults`**.
- **Jeton Plex & adresses serveur = Keychain** (`KeychainStore`, `...ThisDeviceOnly`, non iCloud). Une URL **persistée** (téléchargement, position) ne contient **jamais** le jeton.
- **Portée contenu : Films + Séries uniquement** (Autres vidéos / TV / musique / photos ignorés).
- **Lecture v1 = direct play** via `VideoEngine` ; **pas de transcodage HLS** serveur en v1. Les conteneurs qu'AVPlayer refuse (MKV/HEVC/AC3) exigent **VLC** (`VLCPlayerEngine`, M3b).
- **Un seul écrivain par ensemble de fichiers** ; nouveau code sous des dossiers `Plex/` dédiés pour limiter les conflits.
- **Attribution de commit** : finir chaque message par `Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>`.

## Review Focus

Entrées/pannes impliquées par la spec mais qu'aucun test de tâche n'exercerait sans ces lignes (chacune reçoit son test dans la tâche propriétaire) :

1. **Serveur distant/local et certificats** — un serveur local atteint par IP en HTTPS peut présenter un **certificat non concordant** ; interdiction de `TrustAll`. Attendu : échec **propre** (erreur affichable) ou usage du nom `plex.direct` (cert valide) / HTTP avec consentement. → test dans **Task 2** (`PlexURLBuilder`/garde réseau) + **Task 4**.
2. **`MediaContainer` vide / hub sans items / bibliothèque vide** — attendu : **état vide** affiché, jamais de crash ni de liste fantôme. → test dans **Task 1** (mapping → tableau vide) + **Task 8/11** (VM renvoie « vide »).
3. **Jeton expiré/invalide (401/403) en cours de navigation** — attendu : erreur typée « jeton expiré » remontée (→ bandeau + action Corriger), pas d'écran muet. → test dans **Task 4** (classification d'erreur).
4. **Fichier nécessitant transcodage, VLC absent** — direct play d'un MKV/HEVC quand `VLCPlayerEngine` n'est pas dispo : attendu **message clair**, pas de lecture silencieusement cassée. → test dans **Task 6** (choix moteur/erreur).
5. **URL de téléchargement Plex avec jeton en query-param** — l'URL **stockée** ne doit **jamais** contenir `X-Plex-Token` ; réinjection à la volée. → test dans **Task 2** (masquage/réinjection) + **Task 7**.

---

## File Structure

**Nouveaux (dossiers `Plex/` dédiés) :**
- `Model/Plex/PlexModels.swift` — modèles riches : `PlexServer`, `PlexLibrary`, `PlexHub`, `PlexItem`, `PlexSeason`, `PlexEpisode`, `PlexPerson`.
- `Networking/Plex/PlexDTOs.swift` — DTOs `Codable` (`MediaContainer`, `Metadatum`, `Directory`, `Hub`, `Tag`, resources plex.tv).
- `Networking/Plex/PlexURLBuilder.swift` — fabrique d'URLs (hubs, sections, metadata, search, filtre acteur, image, part/download, timeline) + **masquage/réinjection du jeton** (query-param).
- `Networking/Plex/PlexMapping.swift` — DTO → modèles.
- `Networking/Plex/PlexAPI.swift` — `PlexAPIProtocol` + `PlexAPI` (async/await, session injectable), `PlexError`.
- `Security/PlexCredentialStore.swift` — serveurs (nom/adresse/jeton) + serveur actif + jeton plex.tv optionnel, via `KeychainStore`.
- `Media/PlexProvider.swift` — conforme `MediaProvider` + API Plex riche.
- `Player/PlexPlayback.swift` — `PlexPlaybackURLBuilder` (→ `PlaybackRequest`) + `PlexProgressReporter` (timeline) + `PlexClientIdentifier`.
- `Download/PlexDownloadSource.swift` — stratégie de réinjection source-neutre + politique « direct-play seul ».
- `UI/Plex/PlexHomeView.swift`, `PlexServersView.swift`, `PlexConnectView.swift`, `PlexLibraryView.swift`, `PlexMovieDetailView.swift`, `PlexSeriesDetailView.swift`, `PlexActorTitlesView.swift`, `PlexStateViews.swift` (+ leurs ViewModels `*ViewModel` dans le même fichier, pattern SearchView).

**Modifiés :**
- `Download/DownloadManager.swift` — réinjection **source-neutre** (fournisseur `(DownloadRecord) -> URL?`) au lieu du couplage Xtream dur.
- `App/AppContainer.swift` — construit `PlexCredentialStore` + `PlexProvider` + câble le vault de téléchargement ; purge Plex au retrait.
- `UI/HomeView.swift` — `SectionTabs` : 5ᵉ onglet **Plex** + assets `icon_plex_on/off` ; `PlexHomeView` en `tag(4)`.
- `UI/SearchView.swift` — `SearchViewModel` : résultats Plex (requête **live**) regroupés par source.
- `Assets.xcassets` — 5 jeux d'icônes `icon_<base>_on/off` fournis par l'utilisateur (dont `icon_plex_*`).
- `project.yml` — aucune nouvelle dépendance SPM (Plex = HTTP/JSON natif).

---

### Task 1 : Modèles Plex + DTOs + mapping

**Files:**
- Create: `Model/Plex/PlexModels.swift`, `Networking/Plex/PlexDTOs.swift`, `Networking/Plex/PlexMapping.swift`
- Test: `Tests/PeachTVPlusTests/PlexMappingTests.swift`

**Interfaces:**
- Produces :
  - `struct PlexServer: Identifiable, Equatable { let id: String; var name: String; var address: URL; var isLocal: Bool }` (jeton **hors** modèle — en Keychain).
  - `struct PlexLibrary: Identifiable, Equatable { let id: String; let title: String; let type: PlexLibraryKind }` ; `enum PlexLibraryKind { case movie, show }`.
  - `struct PlexHub: Identifiable, Equatable { let id: String; let title: String; let style: PlexHubStyle; let items: [PlexItem] }` ; `enum PlexHubStyle { case hero, poster }`.
  - `struct PlexItem: Identifiable, Equatable { let ratingKey: String; let type: PlexItemType; let title: String; let year: Int?; let thumbPath: String?; let artPath: String?; let durationMs: Int?; let viewOffsetMs: Int?; let viewCount: Int?; let summary: String?; let rating: Double? }` ; `enum PlexItemType { case movie, show, season, episode }` ; `var isWatched: Bool { (viewCount ?? 0) > 0 }`.
  - `struct PlexSeason`, `struct PlexEpisode` (ratingKey, index, title, durationMs, viewOffsetMs, thumbPath), `struct PlexPerson: Identifiable { let tagKey: String; let tag: String; let role: String?; let thumbPath: String? }`.
  - `enum PlexMapping { static func hubs(_ dto: MediaContainerDTO) -> [PlexHub]; static func items(_ dto: MediaContainerDTO) -> [PlexItem]; static func libraries(_ dto: MediaContainerDTO) -> [PlexLibrary]; static func servers(_ dto: ResourcesDTO) -> [PlexServer]; static func cast(_ dto: MediaContainerDTO) -> [PlexPerson] }`.

- [ ] **Step 1 : Écrire les tests de décodage/mapping (échouent)**

```swift
func testDecodeHubsFromSampleJSON() throws {
    let dto = try JSONDecoder().decode(MediaContainerDTO.self, from: Fixtures.plexHubs)
    let hubs = PlexMapping.hubs(dto)
    XCTAssertEqual(hubs.first?.title, "Continuer à regarder")
    XCTAssertEqual(hubs.first?.items.first?.viewOffsetMs, 2_880_000)
}
func testWatchedFlagFromViewCount() { /* viewCount=1 → isWatched == true ; nil → false */ }
func testEmptyMediaContainerMapsToEmptyArrays() throws { // Review Focus #2
    let dto = try JSONDecoder().decode(MediaContainerDTO.self, from: Fixtures.plexEmpty)
    XCTAssertTrue(PlexMapping.hubs(dto).isEmpty)
    XCTAssertTrue(PlexMapping.items(dto).isEmpty)
}
func testTolerantDecodeSkipsMalformedItem() { /* un Metadatum sans ratingKey est ignoré, pas de throw */ }
```

Ajouter les fixtures JSON (échantillons réels tronqués) dans `Tests/PeachTVPlusTests/Support/PlexFixtures.swift`.

- [ ] **Step 2 : Lancer les tests → FAIL** (types non définis). Run (CI Codemagic) : `xcodebuild -scheme PeachTVPlus -destination 'platform=iOS Simulator,name=iPhone 15' test`.
- [ ] **Step 3 : Définir les DTOs** dans `PlexDTOs.swift` — `MediaContainerDTO`, `Metadatum`, `Directory`, `Hub`, `Tag`, `ResourcesDTO`/`ConnectionDTO`. Décodage **tolérant par élément** (réutiliser le motif `FailableDecodable` de `XtreamAPI`). Clés Plex : `ratingKey`, `type`, `title`, `year`, `thumb`, `art`, `duration`, `viewOffset`, `viewCount`, `summary`, `rating`, `Role`, `Hub`, `Directory`, `Connection`.
- [ ] **Step 4 : Définir les modèles** dans `PlexModels.swift` (signatures ci-dessus) et le `PlexMapping` dans `PlexMapping.swift`.
- [ ] **Step 5 : Lancer les tests → PASS.**
- [ ] **Step 6 : Commit** `feat(plex): modèles, DTOs et mapping tolérant`.

---

### Task 2 : Fabrique d'URLs Plex + masquage/réinjection du jeton

**Files:**
- Create: `Networking/Plex/PlexURLBuilder.swift`
- Test: `Tests/PeachTVPlusTests/PlexURLBuilderTests.swift`

**Interfaces:**
- Consumes : `PlexServer` (Task 1).
- Produces :
  - `struct PlexURLBuilder { let server: PlexServer; func hubs() -> URL; func librarySections() -> URL; func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool) -> URL; func metadata(ratingKey: String) -> URL; func children(ratingKey: String) -> URL; func search(_ query: String) -> URL; func actorTitles(sectionKey: String, tagKey: String) -> URL; func image(path: String, width: Int, height: Int) -> URL; func downloadPart(partKey: String) -> URL; func timeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) -> URL }`
  - **Masquage** : `static func mask(_ url: URL) -> String` (retire `X-Plex-Token` du query → URL stockable) et `static func reinject(_ masked: String, token: String) -> URL?` (réajoute `X-Plex-Token`). `enum PlexSort { case titleAsc, year, addedAt }`.
  - Le jeton est ajouté en **query-param** `X-Plex-Token` à chaque URL produite.

- [ ] **Step 1 : Écrire les tests (échouent)**

```swift
func testHubsURLCarriesToken() { /* .../hubs?...&X-Plex-Token=TKN */ }
func testImageURLUsesTranscodePhoto() { /* /photo/:/transcode?width=&height=&url=<thumb> */ }
func testActorFilterUsesSectionTagKey() { // Review Focus (faisabilité §4.8)
    // /library/sections/<key>/all?actor=<tagKey>
}
func testMaskRemovesTokenAndReinjectRestoresIt() { // Review Focus #5
    let u = builder.downloadPart(partKey: "/library/parts/42/file.mkv")
    let masked = PlexURLBuilder.mask(u)
    XCTAssertFalse(masked.contains("X-Plex-Token"))
    XCTAssertEqual(PlexURLBuilder.reinject(masked, token: "TKN")?.query?.contains("X-Plex-Token=TKN"), true)
}
func testRemoteServerUsesPlexDirectHostFromServerAddress() { // Review Focus #1
    // l'URL part de server.address telle quelle (plex.direct = cert valide) ; aucun TrustAll requis
}
```

- [ ] **Step 2 : Lancer → FAIL.**
- [ ] **Step 3 : Implémenter `PlexURLBuilder`** (construction via `URLComponents` ; jamais de jeton loggé ; `mask`/`reinject` manipulent `queryItems`).
- [ ] **Step 4 : Lancer → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): fabrique d'URLs + masquage du jeton (query-param)`.

---

### Task 3 : Stockage sécurisé des serveurs (Keychain)

**Files:**
- Create: `Security/PlexCredentialStore.swift`
- Test: `Tests/PeachTVPlusTests/PlexCredentialStoreTests.swift`

**Interfaces:**
- Consumes : `PlexServer` (Task 1), `KeychainStore` (existant : `set(_:account:)`, `get(account:)`, `remove(account:)`).
- Produces :
  - `final class PlexCredentialStore { init(keychain: KeychainStore = KeychainStore(service: "com.peachtvplus.app.plex")); func servers() -> [PlexServer]; func token(for serverId: String) -> String?; func upsert(_ server: PlexServer, token: String); func remove(serverId: String); var activeServerId: String? { get set }; var plexAccountToken: String? { get set }; func wipeAll() }`
  - Blob JSON unique (liste des serveurs **sans jeton** + id actif) + un item Keychain par **jeton** (`account = "token.<serverId>"`). `plexAccountToken` = item `account = "plex.account"`.

- [ ] **Step 1 : Écrire les tests** (mémoire/Keychain, calqués sur `KeychainPlaylistStoreTests`) :

```swift
func testUpsertAndReadServerRoundTrip() { /* upsert → servers() contient, token(for:) == "TKN" */ }
func testRemoveServerDropsTokenToo() { /* remove → token(for:) == nil */ }
func testActiveServerPersists() { /* set activeServerId → relecture OK */ }
func testWipeAllClearsServersTokensAndAccount() { // loi 25
}
```

- [ ] **Step 2 : Lancer → FAIL.**
- [ ] **Step 3 : Implémenter `PlexCredentialStore`** (jeton **jamais** en `UserDefaults` — règle CI).
- [ ] **Step 4 : Lancer → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): stockage Keychain des serveurs et jetons`.

---

### Task 4 : Couche réseau `PlexAPI`

**Files:**
- Create: `Networking/Plex/PlexAPI.swift`
- Test: `Tests/PeachTVPlusTests/PlexAPITests.swift` (via `MockURLProtocol` existant)

**Interfaces:**
- Consumes : `PlexURLBuilder` (Task 2), DTOs (Task 1).
- Produces :
  - `protocol PlexAPIProtocol { func hubs() async throws -> MediaContainerDTO; func librarySections() async throws -> MediaContainerDTO; func items(sectionKey: String, sort: PlexSort?, unwatchedOnly: Bool) async throws -> MediaContainerDTO; func metadata(ratingKey: String) async throws -> MediaContainerDTO; func children(ratingKey: String) async throws -> MediaContainerDTO; func search(_ q: String) async throws -> MediaContainerDTO; func actorTitles(sectionKey: String, tagKey: String) async throws -> MediaContainerDTO; func ping() async -> Bool; func postTimeline(ratingKey: String, timeMs: Int, state: PlexPlaybackState, durationMs: Int) async }`
  - `struct PlexAPI: PlexAPIProtocol { init(builder: PlexURLBuilder, token: String, clientId: String, session: URLSession = .shared) }`
  - `enum PlexError: Error, Equatable { case invalidResponse, http(Int), tokenExpired, transport(String), decoding(String); var frenchMessage: String }` — **401/403 → `.tokenExpired`** (Review Focus #3).
  - En-têtes : `Accept: application/json`, `X-Plex-Token`, `X-Plex-Client-Identifier` (Task 6).

- [ ] **Step 1 : Écrire les tests** (`MockURLProtocol` renvoie les fixtures) :

```swift
func testHubsParsesContainer() async throws { /* hubs() → container non vide */ }
func test401MapsToTokenExpired() async { // Review Focus #3
    // MockURLProtocol → 401 ; await => PlexError.tokenExpired
}
func testPingTrueOn200FalseOnError() async { /* ping() reflète l'accessibilité */ }
func testActorTitlesRequestHitsSectionAllWithActorParam() async throws { /* URL interceptée correcte */ }
```

- [ ] **Step 2 : Lancer → FAIL.**
- [ ] **Step 3 : Implémenter `PlexAPI`** (transport calqué sur `XtreamAPI.get`, décodage tolérant, `RedactingLogger` pour les erreurs — **aucune URL avec jeton loggée**).
- [ ] **Step 4 : Lancer → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): couche réseau PlexAPI (async/await, erreurs typées)`.

---

### Task 5 : `PlexProvider` (orchestration + `MediaProvider`)

**Files:**
- Create: `Media/PlexProvider.swift`
- Test: `Tests/PeachTVPlusTests/PlexProviderTests.swift`

**Interfaces:**
- Consumes : `PlexAPIProtocol` (Task 4), `PlexMapping` (Task 1), `PlexCredentialStore` (Task 3), `PlexURLBuilder` (Task 2).
- Produces :
  - `final class PlexProvider: MediaProvider { init(api: PlexAPIProtocol, builder: PlexURLBuilder, token: String) }` — `listItems()`/`resolveStreamURL(_:)` (conformité à plat) **plus** l'API riche :
  - `func homeHubs() async -> [PlexHub]`, `func libraries() async -> [PlexLibrary]`, `func libraryItems(_ library: PlexLibrary, sort: PlexSort?, unwatchedOnly: Bool) async -> [PlexItem]`, `func movieDetail(ratingKey: String) async -> (item: PlexItem, cast: [PlexPerson])?`, `func seriesDetail(ratingKey: String) async -> (item: PlexItem, seasons: [PlexSeason])?`, `func episodes(seasonRatingKey: String) async -> [PlexEpisode]`, `func search(_ q: String) async -> (movies: [PlexItem], shows: [PlexItem])`, `func actorTitles(_ person: PlexPerson, across libraries: [PlexLibrary]) async -> [PlexItem]`.
  - `func streamURL(for item: PlexItem) async -> URL?` et `func downloadPartURL(for item: PlexItem) async -> URL?` (direct-play, via metadata → `Media/Part`).

- [ ] **Step 1 : Écrire les tests** (API mockée) :

```swift
func testHomeHubsMapsFromAPI() async { /* [PlexHub] non vide */ }
func testActorTitlesAggregatesAcrossLibraries() async { // faisabilité §4.8
    // 2 bibliothèques → 2 requêtes par tagKey, résultats fusionnés et dédupliqués par ratingKey
}
func testSearchSplitsMoviesAndShows() async { /* (movies, shows) séparés par type */ }
func testStreamURLNilWhenNoPart() async { /* metadata sans Part → nil, pas de crash */ }
```

- [ ] **Step 2 : Lancer → FAIL.** **Step 3 : Implémenter `PlexProvider`.** **Step 4 : Lancer → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): PlexProvider (hubs, bibliothèques, détail, recherche, acteur)`.

---

### Task 6 : Lecture Plex — `PlaybackRequest` + écriture de progression

**Files:**
- Create: `Player/PlexPlayback.swift`
- Test: `Tests/PeachTVPlusTests/PlexPlaybackTests.swift`
- Modify: (lecture branchée dans les fiches aux Tasks 12/13)

**Interfaces:**
- Consumes : `PlexItem` (Task 1), `PlexURLBuilder`/API (Tasks 2/4), `PlaybackRequest`/`StreamFormat` (existants).
- Produces :
  - `enum PlexClientIdentifier { static var current: String }` — UUID **stable**, persisté (valeur non sensible, `UserDefaults` OK), réutilisé pour `X-Plex-Client-Identifier`.
  - `enum PlexPlaybackURLBuilder { static func request(for item: PlexItem, url: URL) -> PlaybackRequest }` — `isLive: false`, reprise à `viewOffsetMs`.
  - `enum PlexEngineChoice { static func preferred(for ext: String?, vlcAvailable: Bool) -> PlaybackEngineKind; static func unsupportedMessage(ext: String?) -> String? }` — direct-play : AVPlayer pour mp4/m4v/mov ; **VLC** pour mkv/hevc/ts/avi ; si VLC indispo → message clair (Review Focus #4).
  - `actor PlexProgressReporter { init(api: PlexAPIProtocol); func report(ratingKey: String, timeMs: Int, durationMs: Int, state: PlexPlaybackState) }` — throttle (~10 s), envoie `/:/timeline` (write-back, §4.14).

- [ ] **Step 1 : Écrire les tests** :

```swift
func testRequestResumesAtViewOffset() { /* PlaybackRequest.startSeconds == viewOffsetMs/1000 */ }
func testEngineChoiceMkvPrefersVLC() { /* .mkv → .vlc */ }
func testMkvWithoutVLCReturnsUnsupportedMessage() { // Review Focus #4
    XCTAssertNotNil(PlexEngineChoice.unsupportedMessage(ext: "mkv")) // quand vlcAvailable == false
}
func testClientIdentifierStableAcrossCalls() { /* current == current */ }
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): requête de lecture direct-play + report de progression`.

---

### Task 7 : Téléchargement Plex (réinjection source-neutre)

**Files:**
- Modify: `Download/DownloadManager.swift` (fournisseur de réinjection source-neutre)
- Create: `Download/PlexDownloadSource.swift`
- Test: `Tests/PeachTVPlusTests/PlexDownloadTests.swift`

**Interfaces:**
- Consumes : `DownloadRecord`/`DownloadStore` (existants), `PlexURLBuilder.mask/reinject` (Task 2), `PlexCredentialStore` (Task 3).
- Produces :
  - **Refactor `DownloadManager`** : remplacer le fournisseur `(_ playlistId: String) -> XtreamCredentials?` + l'appel direct à `XtreamURLFactory.reinjectCredentials` par un **fournisseur de résolution source-neutre** `let resolve: (_ record: DownloadRecord) -> URL?` (injecté par `AppContainer`). Les deux sources (Xtream, Plex) fournissent leur propre résolution ; le reste de `DownloadManager` est inchangé.
  - `enum PlexDownloadSource { static func resolve(record: DownloadRecord, token: String?) -> URL?; static func isDownloadable(item: PlexItem) -> Bool }` — réinjecte `X-Plex-Token` dans `record.maskedURL` ; **direct-play seulement**.
  - `enqueue` Plex : `contentType` réutilise `.vod`/`.series` ; `maskedURL` = `PlexURLBuilder.mask(downloadPartURL)` ; `playlistId` = `"plex:<serverId>"`.

- [ ] **Step 1 : Écrire les tests** :

```swift
func testXtreamResolutionUnchanged() { /* la résolution Xtream donne la même URL qu'avant (non-régression) */ }
func testPlexResolveReinjectsToken() { // Review Focus #5
    // maskedURL sans jeton + token → URL avec X-Plex-Token ; sans token → nil
}
func testOnlyDirectPlayIsDownloadable() { /* item direct-play → true */ }
```

- [ ] **Step 2→4 : FAIL → refactor + implémenter → PASS** (vérifier que `DownloadLogicTests` existants passent toujours).
- [ ] **Step 5 : Commit** `refactor(download): résolution source-neutre + source Plex`.

---

### Task 8 : Point d'entrée — 5ᵉ onglet + accueil Plex (hubs)

**Files:**
- Modify: `UI/HomeView.swift` (`SectionTabs` + `TabView`), `Assets.xcassets` (icônes `icon_direct/films/series/appareil/plex_on|off` fournies)
- Create: `UI/Plex/PlexHomeView.swift` (vue + `PlexHomeViewModel`)
- Test: `Tests/PeachTVPlusTests/PlexHomeViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexProvider` (Task 5), `PlexCredentialStore` (Task 3), `AppContainer` (Task 16).
- Produces :
  - `@MainActor final class PlexHomeViewModel: ObservableObject { @Published private(set) var hubs: [PlexHub]; @Published private(set) var phase: PlexLoadPhase; func load() async; func reload() async }` ; `enum PlexLoadPhase { case loading, loaded, empty, noServer, error(String) }`.
  - `struct PlexHomeView: View { init(container: AppContainer) }` — en-tête « Plex » + bouton **Bibliothèques** (ouvre `PlexServersView`, Task 9) ; rangées = `hubs` ; états via `PlexStateViews` (Task 14).
  - `SectionTabs` : ajouter l'entrée `("Plex", "plex")` (5ᵉ) ; `HomeView.TabView` : `PlexHomeView(container:).tag(4)` ; élargir `maxWidth` des onglets.

- [ ] **Step 1 : Écrire les tests de VM** (provider mocké) :

```swift
func testPhaseNoServerWhenNoActiveServer() async { /* aucun serveur → .noServer */ }
func testPhaseEmptyWhenNoHubs() async { // Review Focus #2
    // provider renvoie [] → .empty
}
func testLoadedExposesHubsInOrder() async { /* .loaded + hubs dans l'ordre serveur */ }
```

- [ ] **Step 2→4 : FAIL → implémenter VM + vue + onglet + icônes → PASS** (VM testée ; vue/onglet **à valider par la CI**).
- [ ] **Step 5 : Commit** `feat(plex): 5ᵉ onglet + écran d'accueil à hubs`.

---

### Task 9 : Serveurs / bibliothèques (bascule multi-serveurs)

**Files:**
- Create: `UI/Plex/PlexServersView.swift` (vue + `PlexServersViewModel`)
- Test: `Tests/PeachTVPlusTests/PlexServersViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexCredentialStore` (Task 3), `PlexProvider`/`PlexAPI.ping` (Tasks 4/5).
- Produces :
  - `@MainActor final class PlexServersViewModel: ObservableObject { @Published private(set) var servers: [PlexServerRow]; @Published private(set) var libraries: [PlexLibrary]; func load() async; func setActive(_ id: String) async; func refreshStatus() async }` ; `struct PlexServerRow { let server: PlexServer; var status: PlexReachability }` ; `enum PlexReachability { case online, offline, checking }`.
  - `struct PlexServersView: View` — liste serveurs (actif coché, pastille statut, badge local/distant), **Ajouter un serveur** (→ `PlexConnectView`, Task 10), bibliothèques du serveur actif.

- [ ] **Step 1 : Tests VM** :

```swift
func testSetActiveUpdatesStoreAndLibraries() async { /* serveur actif changé + bibliothèques rechargées */ }
func testRefreshStatusMarksOfflineWhenPingFails() async { /* ping false → .offline */ }
func testLibrariesFilteredToMovieAndShowOnly() async { // Global Constraint
    // une bibliothèque "artist"/"photo" est écartée
}
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS** (vue à valider par la CI).
- [ ] **Step 5 : Commit** `feat(plex): écran serveurs/bibliothèques + bascule`.

---

### Task 10 : Connexion d'un serveur (manuel + plex.tv optionnel)

**Files:**
- Create: `UI/Plex/PlexConnectView.swift` (vue + `PlexConnectViewModel`)
- Test: `Tests/PeachTVPlusTests/PlexConnectViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexCredentialStore` (Task 3), `PlexAPI` (Task 4 : `ping`, resources plex.tv), `CleartextConsent` (existant), `URLGuard` (existant).
- Produces :
  - `@MainActor final class PlexConnectViewModel: ObservableObject { @Published var name=""; @Published var address=""; @Published var token=""; @Published private(set) var error: String?; func addManualServer() async -> Bool; func discoverViaPlexAccount(accountToken: String) async -> [PlexServer] }` — valide l'URL (`URLGuard`), **consentement HTTP par serveur** si cleartext, **jamais TrustAll**.
  - `struct PlexConnectView: View` — champs serveur/jeton (masqué) + aide « trouver mon jeton » + bouton optionnel **Se connecter avec plex.tv** (découverte).

- [ ] **Step 1 : Tests VM** :

```swift
func testAddManualServerPersistsToStore() async { /* adresse+jeton valides → serveur en store */ }
func testCleartextHostRequiresConsent() async { // Review Focus #1
    // adresse http:// → error/consentement demandé, pas d'ajout silencieux
}
func testDiscoverViaPlexAccountReturnsServers() async { /* resources mockées → [PlexServer] */ }
func testInvalidURLRejected() async { /* schéma non http/https → refus via URLGuard */ }
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): connexion serveur (manuel + découverte plex.tv optionnelle)`.

---

### Task 11 : Parcourir une bibliothèque (grille)

**Files:**
- Create: `UI/Plex/PlexLibraryView.swift` (vue + `PlexLibraryViewModel`)
- Test: `Tests/PeachTVPlusTests/PlexLibraryViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexProvider.libraryItems` (Task 5), `PosterGrid`/`CategoryDropdown` (existants, réutilisés), `PlexURLBuilder.image` (Task 2).
- Produces : `@MainActor final class PlexLibraryViewModel: ObservableObject { @Published private(set) var items: [PlexItem]; @Published var sort: PlexSort; @Published var unwatchedOnly: Bool; func load() async; func reloadOnFilterChange() async }` ; `struct PlexLibraryView: View { init(library: PlexLibrary, container: AppContainer) }` (grille d'affiches, tri/filtre « non vus »).

- [ ] **Step 1 : Tests VM** :

```swift
func testLoadPopulatesItems() async {}
func testUnwatchedFilterRequeries() async { /* bascule → nouvelle requête items(unwatchedOnly:true) */ }
func testEmptyLibraryYieldsEmptyItems() async {} // Review Focus #2
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS** (grille à valider par la CI).
- [ ] **Step 5 : Commit** `feat(plex): parcours de bibliothèque (grille + tri/filtre)`.

---

### Task 12 : Fiche film + titres d'un acteur

**Files:**
- Create: `UI/Plex/PlexMovieDetailView.swift` (+ VM), `UI/Plex/PlexActorTitlesView.swift` (+ VM)
- Test: `Tests/PeachTVPlusTests/PlexMovieDetailViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexProvider.movieDetail`/`actorTitles` (Task 5), lecture (Task 6), téléchargement (Task 7), `DownloadControl` (existant).
- Produces :
  - `@MainActor final class PlexMovieDetailViewModel: ObservableObject { @Published private(set) var item: PlexItem?; @Published private(set) var cast: [PlexPerson]; func load() async; func play() -> PlaybackRequest?; func download() }` .
  - `struct PlexMovieDetailView: View` — affiche, méta, **Reprendre/Lire** + **Vu**, synopsis, **distribution en pastilles cliquables** → `PlexActorTitlesView(person:container:)` (grille des titres de l'acteur).

- [ ] **Step 1 : Tests VM** :

```swift
func testLoadExposesCast() async { /* cast non vide, cliquable */ }
func testPlayUsesResumeOffset() async { /* play() → request à viewOffset */ }
func testActorTitlesVMAggregates() async {} // relie Task 5
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS** (vues à valider par la CI).
- [ ] **Step 5 : Commit** `feat(plex): fiche film + titres d'un acteur`.

---

### Task 13 : Fiche série (saisons / épisodes)

**Files:**
- Create: `UI/Plex/PlexSeriesDetailView.swift` (+ VM)
- Test: `Tests/PeachTVPlusTests/PlexSeriesDetailViewModelTests.swift`

**Interfaces:**
- Consumes : `PlexProvider.seriesDetail`/`episodes` (Task 5), lecture (Task 6), téléchargement (Task 7).
- Produces : `@MainActor final class PlexSeriesDetailViewModel: ObservableObject { @Published private(set) var seasons: [PlexSeason]; @Published var selectedSeason: Int; @Published private(set) var episodes: [PlexEpisode]; func load() async; func selectSeason(_ n: Int) async; func play(_ episode: PlexEpisode) -> PlaybackRequest? }` ; `struct PlexSeriesDetailView: View` (sélecteur de saison, liste d'épisodes avec reprise + vu/non-vu, distribution cliquable).

- [ ] **Step 1 : Tests VM** :

```swift
func testSelectSeasonLoadsItsEpisodes() async {}
func testEpisodeResumeOffsetSurfaced() async {}
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS.**
- [ ] **Step 5 : Commit** `feat(plex): fiche série (saisons/épisodes)`.

---

### Task 14 : États vides / erreurs

**Files:**
- Create: `UI/Plex/PlexStateViews.swift`
- Test: (couverture via les phases de VM des Tasks 8/9 ; composant visuel à valider par la CI)

**Interfaces:**
- Produces : `struct PlexEmptyServerView`, `PlexErrorBanner(kind:onAction:)`, `PlexEmptyLibraryView` ; `enum PlexBannerKind { case offline(String), tokenExpired(String), libraryEmpty }` avec l'action qui résout (Ajouter/Réessayer/Corriger). Consommés par `PlexHomeView` (phase `.noServer`/`.error`) et `PlexServersView`.

- [ ] **Step 1 : Vérifier** que `PlexLoadPhase`/`PlexReachability` couvrent chaque état (relecture ; tests de phase déjà en Tasks 8/9). Ajouter si besoin un test `testTokenExpiredPhaseSurfacesBanner` dans `PlexHomeViewModelTests`.
- [ ] **Step 2 : Implémenter les vues d'état** et les brancher (fallback `ContentUnavailableView` natif pour les cas simples).
- [ ] **Step 3 : Commit** `feat(plex): états vides et bandeaux d'erreur`.

---

### Task 15 : Recherche globale (résultats Plex)

**Files:**
- Modify: `UI/SearchView.swift` (`SearchViewModel` + sections de résultats)
- Test: `Tests/PeachTVPlusTests/SearchPlexTests.swift`

**Interfaces:**
- Consumes : `PlexProvider.search` (Task 5), `AppContainer.plexProvider` (Task 16).
- Produces : `SearchViewModel` gagne `@Published private(set) var plexMovieResults: [PlexItem]` et `plexSeriesResults: [PlexItem]`, peuplés par une **requête live** (débounce existant `onChange`), **regroupés par source** (section « Plex — Films », « Plex — Séries ») ; ouverture → `PlexMovieDetailView`/`PlexSeriesDetailView`. La recherche FTS locale (IPTV) reste inchangée.

- [ ] **Step 1 : Tests** :

```swift
func testSearchQueriesPlexLiveAndGroupsResults() async { /* q → plexMovieResults/plexSeriesResults peuplés */ }
func testEmptyPlexSearchLeavesLocalResultsIntact() async {} // non-régression
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS** (sections UI à valider par la CI).
- [ ] **Step 5 : Commit** `feat(search): résultats Plex en direct, regroupés par source`.

---

### Task 16 : Câblage `AppContainer` + purge + iPad

**Files:**
- Modify: `App/AppContainer.swift`, (vérif) `UI/HomeView.swift`, lecture branchée dans les fiches
- Test: `Tests/PeachTVPlusTests/AppContainerPlexTests.swift`

**Interfaces:**
- Consumes : toutes les pièces précédentes.
- Produces :
  - `AppContainer` expose `let plexCredentials: PlexCredentialStore` et `func plexProvider() -> PlexProvider?` (construit depuis le serveur actif + jeton) ; câble la **résolution de téléchargement source-neutre** (Task 7) pour router Xtream **et** Plex.
  - **Purge** : au retrait d'un serveur Plex et à l'effacement loi 25 (`removePlaylist`/dernière liste), supprimer serveurs+jetons Plex (`plexCredentials.wipeAll`) et les téléchargements `playlistId == "plex:*"`.
  - **iPad** : Plex s'intègre au `NavigationSplitView` de niveau app — **pas** de split-view imbriqué (servers/bibliothèques au niveau colonne/contenu).

- [ ] **Step 1 : Tests** :

```swift
func testDownloadResolutionRoutesXtreamAndPlex() { /* un record plex:* résolu par la source Plex, un Xtream par la sienne */ }
func testWipeAllAlsoClearsPlex() { // loi 25
    // removePlaylist dernière liste → plexCredentials vidé + téléchargements plex:* supprimés
}
```

- [ ] **Step 2→4 : FAIL → implémenter → PASS.** Vérifier que `AppFlowTests` existants passent.
- [ ] **Step 5 : Commit** `feat(plex): câblage AppContainer, purge loi 25, intégration iPad`.

---

## Notes d'exécution (équipe DevRed1140-iOS)

- **Préflight CI Doctor OBLIGATOIRE avant tout push** (relecture contre `references/codemagic-gotchas.md`).
- Workflow CI : `build-test` (simulateur) suffit pour les tests unitaires ci-dessus. **Device obligatoire** (`ios-ipa-unsigned`) dès que le **chemin VLC réel** est exercé (lecture direct-play MKV/HEVC) — non couvert par le simulateur.
- Recette réelle : un **vrai serveur Plex** de l'utilisateur (local + distant via plex.direct), jeton réel, lecture + téléchargement + reprise write-back.
- `project.yml` : aucune dépendance SPM ajoutée (Plex = HTTP/JSON natif).
