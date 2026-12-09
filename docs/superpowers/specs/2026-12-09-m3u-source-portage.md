# Fiche de portage — Connexion M3U (lien) — Android v1.23 → iOS

> Auteur : `red1140-ios-porteur`, 2026-12-09. **Brief pour le dev iOS : aucun code écrit ici.**
> Source Android (lecture seule) : `mytv-player/` — `data/remote/M3uParser.kt` (contient aussi
> `M3uClient`), `data/model/Playlist.kt` (`PlaylistType`, `M3uLink`), `data/repository/XtreamRepository.kt`
> (`refreshM3u`, `addM3uPlaylist`, `m3uStreamUrl`), `data/local/SecureSessionStore.kt`,
> `ui/login/LoginViewModel.kt` + `PlaylistForm.kt`, `ui/settings/SettingsScreen.kt`, `strings.xml` (`m3u_*`).

## 0. Résumé

Une liste de lecture peut être un **lien M3U** (une seule URL de playlist) au lieu d'un abonnement
Xtream. Elle alimente **uniquement l'onglet Direct** : chaînes + logos (`tvg-logo`) + catégories
(`group-title`). **Pas de films, pas de séries, pas d'EPG, pas de rattrapage.** Le lien est un
**secret** (jeton possible).

Taille : **M**. Risque : **moyen** (aucune dépendance binaire, aucun appareil spécial ; le risque
est de laisser fuiter le lien ou d'envoyer des appels Xtream vers un hôte M3U). Dépendance
préalable : aucune. Valeur : élevée (beaucoup d'utilisateurs IPTV n'ont qu'un lien M3U).

### Hors périmètre (à ne PAS porter dans ce lot)
- **EPG M3U / XMLTV** : le code Android actuel contient déjà un `M3uEpgRepository` (`url-tvg`,
  `Playlist.epgUrl`, table `m3u_epg_*`, dialogue « Guide horaire » dans Réglages) — c'est une
  évolution **postérieure** à la v1.23 documentée (fichiers Android encore non commités :
  `Daos.kt`, `Entities.kt`). **Hors lot** : iOS livre « EPG vide » comme la v1.23 ; ne pas lire
  `url-tvg`. Fiche séparée à rédiger à la release Android correspondante (le garde-fou SSRF
  « hôtes internes refusés » du XMLTV Android y sera à reprendre).
- Édition d'un lien M3U existant, renommage, HLS fabriqué pour Cast.

## 1. Comportement attendu, écran par écran

### 1.1 Formulaire de connexion / ajout de liste (`LoginView`, utilisé au 1er lancement ET en feuille depuis Réglages)
- En tête du formulaire : sélecteur **à deux choix « Xtream » / « M3U (lien) »** (SwiftUI :
  `Picker` en style `.segmented`, idiome iOS des « chips » Android ; défaut = Xtream). Le choix
  n'existe qu'à l'**ajout** (masqué en édition — l'édition d'un lien M3U n'existe pas).
- Choix **Xtream** : formulaire actuel **inchangé**.
- Choix **M3U (lien)** : un seul champ « Lien de la playlist M3U (http:// ou https://) » (clavier
  URL, sans majuscule auto, sans autocorrection, `.privacySensitive()`), texte d'aide :
  « Seules les chaînes Direct sont chargées ; films et séries ne sont pas disponibles. »
  (la phrase Android sur le guide XMLTV est **omise** : hors lot). Bouton « Se connecter »
  désactivé tant que le champ est vide. Les saisies Xtream et M3U sont conservées chacune quand
  on bascule (comme Android).
- **Validation à la soumission** (`M3uLink.normalize`, voir §2) : si invalide →
  « Lien invalide : entrez une adresse http:// ou https://. »
- **HTTPS d'abord** : si le lien tapé est en `http://`, on tente **d'abord** la variante
  `https://` (même hôte/port/chemin) ; si cet essai échoue (réseau, pas contenu vide, pas doublon),
  on affiche l'alerte de **consentement HTTP** : « Cette playlist ne semble pas accessible en
  HTTPS. En continuant, le lien (qui peut contenir un jeton ou des identifiants) sera envoyé en
  clair (HTTP) sur ce réseau. Continuer quand même ? » [Annuler] [Autoriser le HTTP]. « Autoriser »
  → `CleartextConsent.grant(host:)` puis tentative en HTTP. Un lien tapé en `https://` n'a jamais
  de bascule HTTP. Un lien `http://` pour lequel l'hôte a **déjà** un consentement : tenter quand
  même HTTPS d'abord, sans reposer la question si HTTP réussit ensuite.
- Succès : feuille fermée / bascule vers le shell ; **le champ lien est vidé** de l'état de la
  vue (et du view-model) — le lien n'existe plus qu'au Keychain.
- **Messages d'erreur** (FR, sans jamais citer le lien) :
  | Cas | Message |
  |---|---|
  | lien invalide (schéma, hôte absent, caractères de contrôle) | « Lien invalide : entrez une adresse http:// ou https://. » |
  | réseau / HTTP non 2xx / dépassement de taille ou de délai | « Impossible de télécharger cette playlist. Vérifiez le lien et votre connexion. » |
  | **`emptyPlaylist`** (équivalent `LoginResult.EmptyPlaylist`) : joignable mais 0 chaîne exploitable | « Ce lien ne contient aucune chaîne lisible (playlist M3U vide ou invalide). » |
  | doublon (même lien déjà dans les listes) | « Cette playlist M3U est déjà dans vos listes de lecture. » |
  Les cas `invalidCredentials` / `expired` de `LoginResult` n'existent pas pour M3U.
- iPhone vs iPad : même formulaire (feuille `.formSheet` sur iPad déjà en place). Rien de spécifique.

### 1.2 Direct (`LiveView`)
- Une liste M3U **active** peuple le Direct comme Xtream : menu de catégories (= valeurs de
  `group-title`, plus « Sans catégorie » pour les chaînes sans groupe/`#EXTGRP`), grille de
  chaînes avec logo `tvg-logo` (Nuke, via `URLGuard`), nom (repli « Chaîne N » si vide).
  « ★ Favoris » et « Toutes les chaînes » synthétiques inchangés ; appui long favori/cacher
  inchangé (scopé `playlistId`).
- **Catégorie par défaut** : la règle « Québec » s'applique si présente, sinon la 1re (déjà le cas).
- **EPG vide** : les lignes de la grille n'affichent aucun horaire, **sans message d'erreur ni
  spinner permanent** (état « pas de guide » silencieux) ; aucun appel Xtream ne part. Pas de
  bouton « Rattrapage » (`hasArchive = false`).
- Lecture d'une chaîne : lecteur actuel (AVPlayer / VLC selon le flux), glissé de chaîne ±,
  badge logo+nom 5 s inchangés. Aucune variante HLS fabriquée pour AirPlay/Cast : on diffuse
  l'URL telle quelle (Android : « le Cast ne lira que s'il est déjà HLS »).
- État vide (playlist devenue vide après rafraîchissement) : message existant « Aucune chaîne »
  + cause (voir §2.6), jamais un vide muet.
- Tirer pour rafraîchir (déjà là) : re-télécharge le M3U (force, sans le délai mini de 30 s).

### 1.3 Films, Séries, Recherche, Favoris, Téléchargements pour une liste M3U active
- **Films / Séries** : listes **vides** (aucune requête réseau). **Déviation iOS assumée** : afficher
  un `ContentUnavailableView` « Cette liste M3U ne contient que des chaînes Direct. » plutôt qu'une
  grille muette (Android = no-op silencieux). Texte via `String(localized:)`.
- **Recherche** : ne trouve que des chaînes (le cache GRDB ne contient que des chaînes) ; les
  sections Films/Séries restent vides ; Plex inchangé.
- **Favoris** : seuls les favoris Direct de cette liste existent ; ouverture = lecture via la
  table d'URL en mémoire (§2.5).
- **Téléchargements** : le Direct n'est pas téléchargeable → rien à faire.
- **Test de vitesse** : utilise une chaîne du cache ; doit passer par le même résolveur d'URL
  (sinon « Connecte une liste de lecture d'abord » à tort).

### 1.4 Réglages (`SettingsView`)
- Section « Listes de lecture » : une liste M3U s'affiche **nom = hôte du lien** (jamais le lien,
  jamais le chemin/la query) et **sous-titre = « M3U (lien) »** (à la place du nom d'utilisateur).
- **Pas de swipe « Modifier »** (crayon Android masqué) pour une liste M3U ; « Retirer » et la
  bascule restent. Aucune ligne « mot de passe / Afficher » (n'existe pas pour M3U ; l'actuelle
  `EditPlaylistView` ne doit jamais s'ouvrir sur une liste M3U — garde dans le code, pas seulement
  dans l'UI).
- Section « Sécurité » (`securitySection`) : liste aujourd'hui les listes dont
  `credentials.isSecure == false`. Pour une M3U en `http://`, afficher le toggle
  « Autoriser le HTTP pour <hôte> » comme pour Xtream (révocation du consentement). Le pied de page
  dit « vos identifiants » — acceptable, ou « vos identifiants ou jeton » (au choix du dev, FR).
- « Se connecter / ajouter une liste » ouvre la même feuille `LoginView` avec le sélecteur.

## 2. Équivalences Kotlin → Swift

### 2.1 Modèle (`Model/Playlist.swift`)
| Android | iOS |
|---|---|
| `enum PlaylistType { XTREAM, M3U }` | `enum PlaylistKind: String, Codable { case xtream, m3u }` |
| `Playlist.m3uUrl: String?` (secret) | `Playlist.m3uURL: String?` — **secret** ; `description`/`debugDescription` le masquent (`m3uURL=***`) |
| `Playlist.credentials` = gabarit d'affichage pour M3U | idem : `XtreamCredentials(serverUrl: <origine>, username: <hôte>, password: "")` **uniquement pour l'affichage** |
| id local **aléatoire** | iOS : l'id d'une liste Xtream est dérivé (FNV serveur+user). Pour M3U : **id aléatoire** `"m3u-" + UUID().uuidString`, **persisté** dans le blob (jamais recalculé, jamais dérivé du lien). Le doublon se détecte en comparant les liens normalisés (casse insensible) dans le store. |
| `PlaylistSummary` sans secret | l'UI ne reçoit que `displayName` (hôte), `originLabel`, `kind` — jamais `m3uURL`. `SessionViewModel.playlists` expose des `Playlist` : ajouter une vue (`PlaylistRow` / propriétés calculées) et **ne pas** lire `m3uURL` dans les vues. |

Piège central : aujourd'hui **tout** le code lit `playlist.credentials` / `activeCredentials` /
`activeFactory` (Xtream). Avec le gabarit d'affichage, `activeCredentials` serait non-nil pour une
M3U et **un appel `player_api.php` partirait vers l'hôte du M3U**. Règles obligatoires :
- `XtreamRepository.activeCredentials` et `container.activeFactory` renvoient **`nil`** quand la
  liste active est M3U ;
- `currentAPI()` → `nil` ⇒ `fullEpg`/`shortEpg`/`movieDetail`/`seriesDetail`… renvoient déjà `[]`/`nil` ;
- `CredentialsVault.set` **exclut** les listes M3U (le `DownloadManager` n'a pas à réinjecter
  `__cred__` pour elles) ;
- test unitaire dédié : « liste M3U active ⇒ `activeFactory == nil` ET aucune requête `player_api`
  émise » (via `URLProtocol` factice).

### 2.2 Normalisation du lien — `M3uLink` (nouveau, pur, testable)
Reprise de `M3uLink.normalize` Android :
1. `trim` ; vide ou contenant un caractère de contrôle (`CharacterSet.controlCharacters`/ISO control) → `nil`.
2. Pas de `://` : si ça ressemble à `schéma:reste` (regex `^[A-Za-z][A-Za-z0-9+.-]*:(?!\d+(/|$))`)
   → `nil` (refus net de `javascript:`, `file:`, `content:`, `data:`) ; sinon préfixer `http://`
   (cas « serveur.com:8080/liste.m3u »).
3. Schéma (minuscules) ∈ **{`http`, `https`}** sinon `nil` ; `URLComponents` valide avec `host` non vide.
4. Retourne `URL.absoluteString` canonique.
Aussi : `httpsVariant(_:)` (`http://…` → `https://…`, sinon `nil`), `isSecure`, `origin(_:)`
(`scheme://hôte[:port]`, port omis si défaut 80/443 — **sans** chemin, query ni `user:pass@`),
`host(_:)`. `URLGuard.isPlayable` reste la dernière barrière avant lecture/chargement d'image.

### 2.3 Parseur — `M3uParser` (nouveau `Networking/M3uParser.swift`, pur, **sans E/S ni log**)
Entrée : `Data` (ou séquence de lignes) UTF-8 (décodage tolérant : octets invalides remplacés, BOM
`U+FEFF` retiré en tête de ligne) ; sortie : `[M3uEntry]`.
`M3uEntry { name: String, logo: String?, group: String?, url: String }` — `Sendable`,
`description` = `M3uEntry(name=…, url=***)` (le champ `tvgId` Android n'est **pas** repris : EPG hors lot).
Règles (constantes exactes Android) :
- `MAX_ENTRIES = 60_000` — on **arrête** la lecture à 60 000 entrées ; `MAX_LINE = 8_192`
  (caractères : le surplus d'une ligne géante est ignoré sans l'allouer, pas d'OOM) ;
  `MAX_TEXT = 200` (nom, groupe tronqués à 200 après nettoyage).
- Lignes lues en séparant sur `\n`, `\r` retiré ; ligne vide ignorée.
- `#EXTM3U` (insensible à la casse) : ignoré (en-tête). Autres `#…` (`#EXTVLCOPT`, commentaires) : ignorés.
- `#EXTINF` (insensible à la casse) : corps = après le 1er `:` ; **1re virgule HORS guillemets**
  (`"` ou `'`) sépare attributs et libellé (un `group-title` peut contenir une virgule).
  Attributs : regex `([A-Za-z0-9_\-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')`, clé en minuscules, **1re
  occurrence gagne**.
  - `name` = `tvg-name` nettoyé s'il est non vide, sinon libellé nettoyé ;
  - `logo` = `tvg-logo` (trim) **seulement si http/https** (sinon `nil`) ;
  - `group` = `group-title` nettoyé (vide → `nil`).
- `#EXTGRP:<groupe>` : mémorisé comme groupe de repli **pour la prochaine URL seulement** (puis remis à `nil`) ;
  le `group-title` de l'`#EXTINF` l'emporte.
- Ligne non-`#` = URL de flux : `httpOnly` — trim, longueur ≤ 8 192, **aucun caractère de contrôle ni
  espace**, préfixe `http://` ou `https://` (insensible à la casse) ; sinon **ignorée** (`rtmp:`,
  `rtsp:`, `udp:`, `file:`, `content:`, `javascript:`…). **Dédoublonnage par URL** (1re occurrence
  gardée). Après chaque URL (valide ou non), `pending` et `#EXTGRP` sont remis à zéro.
- `clean` = retirer les caractères de contrôle, `trim`, `prefix(200)`.
- Une `#EXTINF` sans URL derrière est abandonnée (remplacée par la suivante).
- Algorithme **itératif en une passe** (pas de `split` géant en mémoire sur 64 Mo si évitable ;
  l'accumulation de `[Substring]` est tolérée tant que le plafond 64 Mio est respecté).
- **Piège Android à ne pas reproduire** : `Regex` et `Char.isISOControl` Kotlin ≠ Swift ; ne pas
  porter le `String.take` au niveau UTF-16 — compter en `Character` (ou `unicodeScalars`) pour ne
  pas couper un emoji au milieu d'un surrogate.

Identifiants (CryptoKit, `import CryptoKit`) :
- `channelId(url) = "m3u_" + SHA256(url.utf8).hexString.prefix(20)` — hex **minuscule**, **20**
  premiers caractères (constantes exactes Android). `url` = l'URL de flux **telle que parsée**
  (pas re-normalisée) : l'id doit être identique à Android pour un même flux.
- `categoryId(group) = group == nil ? "m3u_g_none" : "m3u_g_" + SHA256(group.utf8).hex.prefix(12)`.
- Libellé de la catégorie sans groupe : « Sans catégorie » ; chaîne sans nom : « Chaîne \(index + 1) »
  (index 0-based dans l'ordre du fichier, après dédoublonnage).
- Remarque : l'id de chaîne est stable d'un rafraîchissement à l'autre → favoris/masquées conservés.
  C'est un hash tronqué non salé d'une URL pouvant contenir un jeton : accepté pour la parité (jeton
  à forte entropie), **à mentionner à l'audit** (§5).

### 2.4 Téléchargement — `M3uClient` (nouveau `Networking/M3uClient.swift`)
Équivalent de l'OkHttp « sans intercepteur de log, cap 64 Mo / 90 s » :
- **Session dédiée** (jamais `URLSession.shared`) : `URLSessionConfiguration.ephemeral`,
  `urlCache = nil`, `requestCachePolicy = .reloadIgnoringLocalCacheData`, `httpCookieStorage = nil`,
  `httpShouldSetCookies = false`, `waitsForConnectivity = false`,
  `timeoutIntervalForRequest = 30` (≈ readTimeout Android 30 s ; URLSession n'a pas de connectTimeout
  séparé — Android : 15 s, on accepte la différence), `timeoutIntervalForResource = 90`
  (≈ callTimeout 90 s). Pas de journalisation réseau (aucun `os_log` du `URLRequest`/de l'URL).
- **Plafond de taille 64 Mio = 67 108 864 octets** (constante `MAX_BYTES = 64 * 1024 * 1024`) :
  deux garde-fous — (a) `expectedContentLength > MAX_BYTES` ⇒ annuler d'emblée ; (b) compter
  les octets reçus et **annuler la tâche dès dépassement** (le `Content-Length` peut mentir ou
  manquer ; gzip : compter les octets **décompressés** reçus par l'app). Implémentation conseillée :
  `URLSessionDataDelegate` (`didReceive data`) qui accumule dans un `Data` borné et appelle
  `cancel()` au dépassement ; **ou** `session.bytes(for:)` itéré avec compteur (plus lent sur 64 Mo,
  OK). Erreur dédiée `M3uError.tooLarge` (« Playlist trop volumineuse »), message sans URL.
- **Schéma** : refuser toute URL dont le schéma ∉ {http, https} avant la requête
  (`M3uError.schemeNotAllowed`), `URLGuard.isPlayable` en plus.
- **Redirections** (`URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:…)`) :
  refuser (`completionHandler(nil)`) toute redirection **https → http** ; refuser tout schéma ∉
  {http, https} ; une redirection vers un **autre hôte en https** est **autorisée** (les
  fournisseurs redirigent vers un CDN) ; une redirection vers un hôte en **http** n'est autorisée
  que si `CleartextConsent.hasConsented(host:)` pour cet hôte. **Ne pas réutiliser
  `PlexRedirectGuard.allows`** (il interdit tout changement d'hôte) : écrire une règle pure
  `M3uRedirectPolicy.allows(from:to:consent:)` testable. Limite de 10 sauts (défaut URLSession).
- **Statut** : `HTTPURLResponse.statusCode` hors 200…299 ⇒ `M3uError.http(code)` (le message à
  l'écran reste le message générique « Impossible de télécharger… » ; le code peut aller au log
  sous forme `"M3U : HTTP \(code)"`, jamais l'URL).
- **Hors du main actor** : téléchargement + parsing dans une `Task` détachée / acteur dédié (60 000
  entrées ; ne jamais parser sur le main thread). Annulable (`Task.checkCancellation`).
- `fetch(url) async throws -> [M3uEntry]` ; **0 entrée ⇒ `M3uError.emptyPlaylist`** (≠ panne réseau).
- Renvoie aussi rien d'autre (pas d'`url-tvg`).
- Pas de `User-Agent` spécial côté Android (OkHttp par défaut) ; certains fournisseurs M3U filtrent
  l'UA : si la recette trouve un lien refusé en 403, c'est une piste (non reproduit côté Android).

### 2.5 Table d'URL de flux en mémoire — `M3uStreamTable`
Équivalent de la map `m3uUrls` Android (**EN MÉMOIRE seulement**) :
- `final class M3uStreamTable: @unchecked Sendable` (ou `actor`) : `[channelId: String]` +
  `loadedAt: Date`, protégé par verrou ; `replace(with:)`, `url(for:)`, `clear()`, `isEmpty`.
- **Jamais** écrite en GRDB, en fichier, en `UserDefaults`, en cache d'état, ni dans `FavoriteRecord`
  (le favori ne stocke que `itemId = m3u_…`, `name`, `posterURL` = logo).
- Rempli à chaque synchro réussie ; **vidée** à la bascule de liste (`resetForSourceChange`), au retrait
  de la liste, à « tout effacer ».
- `streamURL(for channelId) async throws -> URL` : si l'id est absent (relance de l'app, ou
  cache GRDB présent mais table vide) → recharge la playlist (`force = table.isEmpty`) puis relit ;
  introuvable ⇒ `M3uError.channelNotFound` → message « Cette chaîne n'est plus dans la playlist. ».
- **Anti-martèlement** : un seul téléchargement concurrent (mutex/`Task` partagée) et délai minimum
  **30 s** (`M3U_MIN_INTERVAL = 30`) entre deux téléchargements, sauf `force` (tirer pour
  rafraîchir) ou table vide.
- Garde d'époque identique à Xtream : capturer `playlistEpoch`, abandonner l'écriture si la liste
  active a changé pendant le téléchargement.

### 2.6 Branchement de la source Direct (sans casser Xtream ni GRDB)
**Principe** : le reste de l'UI lit **toujours** le cache GRDB. On ajoute une 2ᵉ source de
synchro, pas une 2ᵉ voie de lecture.
- `CatalogSyncService.sync()` : brancher sur le type de la liste active.
  - Xtream : code **inchangé**.
  - M3U : `let entries = try await m3u.fetch(link)` → mapper en `[Category]` (`contentType: .live`,
    dédupliquées par `categoryId`, ordre d'apparition) + `[LiveChannel]`
    (`id = channelId(url)`, `iconURL = logo`, `categoryId`, `epgChannelId = nil`, `hasArchive = false`),
    remplir la `M3uStreamTable`, puis `catalog.saveCategories(...)` + `catalog.saveLiveChannels(...)`
    (mêmes appels que Xtream ; **films/séries : ne rien appeler**). Le cache catalogue a déjà été
    vidé par `resetForSourceChange` (donc films/séries vides).
  - Même règle que Xtream : n'écrire qu'après succès complet et si l'`epoch` n'a pas changé ;
    sinon ne pas écraser un cache utile. `lastError` = message FR de §1.1 (sans secret).
  - Remplacement **complet** du Direct (Android : `clear LIVE` + `clearAll` en transaction) : vérifier
    que `saveLiveChannels` ne laisse pas de chaînes périmées d'un rafraîchissement précédent
    (si c'est un simple `upsert`, ajouter une purge des chaînes/catégories `live` du cache avant
    l'écriture, **dans une transaction GRDB**, sans toucher favoris/masquées ni films/séries).
    Le `CatalogStore` actuel n'a pas de « clear live seulement » : l'ajouter (méthode additive, **aucune
    migration de schéma**).
- **`playlistId`** : l'id aléatoire de la liste M3U scope favoris/masquées comme pour Xtream (rien à changer).
- **Résolution d'URL de lecture — point de changement le plus large** : 6 sites appellent
  aujourd'hui `container.activeFactory.map { … liveStreamURL(id:) }` de façon **synchrone**
  (`LivePlayerView.liveRequest`, `FavoritesView.liveRequest`, `SearchView.liveRequest`,
  `SpeedTestSection`, `EpgProgrammeRow.catchupRequest` (Xtream seulement), `LiveView` via
  `LivePlayerView`). Créer **un seul point d'entrée** `AppContainer.liveRequest(for channel:) async -> PlaybackRequest?` :
  liste active Xtream → `PlaybackURLBuilder.live(channel, factory:)` (comportement actuel) ;
  liste M3U → `PlaybackRequest(url: await m3u.streamURL(for: channel.id), title: channel.name, isLive: true)`.
  Les 4–5 sites passent par lui (appel dans un `Task`, ajouter un état « chargement » court).
  Pour `FavoritesView`, `record.itemId` suffit (`LiveChannel` minimal ou surcharge par id).
- **Ordre/limite** : `CatalogStore.liveChannels(categoryId:limit:)` trie par **nom** et plafonne à
  1000 dans `LiveView.reloadChannels`. Avec un M3U de 60 000 chaînes, « Toutes les chaînes » et une
  catégorie géante seraient tronquées. **Déviation assumée** : tri par nom conservé (pas de colonne
  `num` → aucune migration, Android trie par ordre du fichier) ; pour M3U, relever la limite
  d'affichage ou paginer (`offset`) dans `LiveView` — décision du dev, à valider en recette (§6).
- **Recherche** : `searchLiveChannels` (FTS5) fonctionne tel quel sur les chaînes mises en cache.
- **Hors-ligne/lancement** : au lancement avec une liste M3U active, le cache GRDB permet d'afficher
  le Direct immédiatement ; la table d'URL est vide → remplie en tâche de fond à l'ouverture du Direct
  (sinon au 1er « play »).

### 2.7 Stockage du lien secret (`Security/KeychainPlaylistStore.swift`)
- Le lien est un champ du **même blob JSON** Keychain (`account = "xtream_playlists_v2"`,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, non iCloud) — **aucun autre emplacement**.
- `PersistedPlaylist` gagne deux champs **optionnels** : `type: String?` (absent ⇒ `"xtream"`) et
  `m3uUrl: String?`, plus `id: String?` (id aléatoire des listes M3U ; absent pour Xtream = id
  dérivé comme aujourd'hui). Pour une M3U : `serverUrl = origine`, `username = hôte`,
  `password = ""` (gabarit d'affichage, aucun secret). **Rétro-compatibilité obligatoire** : un blob
  existant (sans ces clés) doit se décoder sans réinitialisation (sinon le blob est vu « corrompu » et
  **effacé** = perte de toutes les listes Xtream de l'utilisateur ; test dédié `KeychainPlaylistStoreTests`).
- `toState()` : pour `type == "m3u"` avec `m3uUrl` non vide → `Playlist(kind: .m3u, id: item.id, …)` ;
  M3U avec lien manquant/vide → entrée **ignorée** (pas de crash).
- Interdits : `UserDefaults` (règle CI n°3), fichier, GRDB, `@AppStorage`, `Info.plist`, pasteboard
  persistant, état SwiftUI restauré (`@SceneStorage`), `Codable` automatique sur `Playlist`
  (il n'est pas `Codable` à dessein — le rester).

### 2.8 Consentement HTTP (`Security/CleartextConsent`)
- Même mécanisme que Xtream : consentement **par hôte** (`grant/revoke/hasConsented`), clé
  `cleartext.consent.<host>` en `UserDefaults` (l'hôte n'est pas un secret ; **jamais** le lien).
- Un lien M3U `http://` n'est téléchargé que si `maySendCredentials(to: url)` est vrai (consentement
  de l'hôte) — appliquer ce test **dans `M3uClient`** (ceinture), pas seulement dans le view-model.
- ATS : `NSAllowsArbitraryLoads = true` (project.yml) ⇒ le blocage réel du clair est **dans le code** :
  c'est pourquoi le test ci-dessus et la règle de redirection sont obligatoires.
- Les flux listés par un M3U peuvent être en `http://` sur d'autres hôtes. **Décision de parité** :
  le consentement donné pour le lien de la playlist **couvre** les flux qu'elle liste (Android :
  consentement uniquement à l'ajout). Ne pas demander un consentement par hôte de flux (inutilisable
  avec des milliers de chaînes). **À soumettre à l'audit sécurité** (§5).
- Un M3U en HTTPS dont certains flux sont en HTTP est normal et permis (ATS ouvert).

## 3. Règles de sécurité (non négociables)

1. **Règle CI n°1** — pas de `TrustAll` : l'`URLSession` M3U n'implémente aucun
   `urlSession(_:didReceive:)` qui accepte un certificat arbitraire.
2. **Règle CI n°2** — `print(…)` contenant une URL/secret : **interdit**. Plus largement, **aucune
   URL M3U (lien, flux, logo, `url-tvg`) dans un `print`, `NSLog`, `os_log`, message d'erreur,
   `error.localizedDescription` affiché ou logué sans passer par `RedactingLogger`**.
   - **Trou de la règle actuelle** : `RedactingLogger.redact` ne masque que `username=`, `password=`,
     `X-Plex-Token=` et les segments `/live|movie|series|timeshift/u/p/`. Une URL M3U arbitraire
     (`…/get.php?token=XYZ`, `…/playlist/AbCdEf.m3u`) **n'est PAS masquée**. Action : (a) ne jamais
     passer un lien M3U à `RedactingLogger` — journaliser seulement `type d'erreur` / `code HTTP` /
     nombre d'entrées ; (b) en filet, ajouter à `redact` un motif qui masque **toute** URL
     `https?://\S+` en `***` pour le seul chemin M3U (ou une fonction `redactURLs`), avec test
     dans `RedactingLoggerTests` ; (c) **ne jamais interpoler** `NSError`/`URLError` bruts : leur
     `description` contient l'URL (`NSURLErrorFailingURLStringErrorKey`). Convertir en `M3uError`
     (cas énumérés, sans valeur associée contenant l'URL) **à la frontière du client**.
   - `M3uError` : `invalidLink`, `schemeNotAllowed`, `http(Int)`, `network`, `tooLarge`, `timeout`,
     `emptyPlaylist`, `channelNotFound` — aucune valeur associée de type `URL`/`String` d'URL.
   - Étendre le `grep` CI n°2 : ajouter `m3u` aux motifs (`print\(.*(…|m3u|M3u)`) pour attraper
     `print(m3uURL)`.
3. **Règle CI n°3** — pas de `UserDefaults.*(password|username|credential)` : le lien M3U ne va
   dans **aucun** `UserDefaults`. Ajouter le mot `m3u` à ce motif CI (`UserDefaults.*(…|m3u)`).
4. **Allowlist de schémas** : `http`/`https` partout (`M3uLink.normalize`, parseur flux **et** logo,
   `M3uClient`, redirections, `URLGuard.isPlayable` avant lecture et avant chargement d'image Nuke).
5. **Aucune URL de flux persistée en clair** : ni GRDB, ni fichier, ni `FavoriteRecord`, ni
   `PlaybackPositionRecord`, ni réglages de reprise. Le seul secret au repos = le lien, dans le blob
   Keychain. Les chaînes M3U ne sont **pas** téléchargeables ⇒ aucun `DownloadRecord.maskedURL` M3U ;
   si un jour une chaîne M3U devait entrer au téléchargement, il faudrait un résolveur dédié
   (`DownloadURLResolving`) — **hors lot, interdire pour l'instant**.
6. **Affichage** : l'UI ne montre que **origine + hôte** (`M3uLink.origin/host`), jamais chemin,
   query ni `user:pass@`. Accessibilité (VoiceOver) : mêmes libellés, pas le lien.
7. **Pas de cache disque du lien** : `URLCache` désactivé sur la session M3U ; pas de cookies.
8. **Aperçu / capture** : le champ lien est `.privacySensitive()` ; si l'app dispose d'un masquage
   de l'aperçu du sélecteur d'apps pour la saisie d'identifiants (CLAUDE.md : « ajout sous masquage
   d'aperçu »), le réutiliser pour cette feuille. (Aucune occurrence trouvée dans `Sources/` au
   2026-12-09 → à confirmer avec `red1140-ios-security`.)
9. **Loi 25 / « tout effacer »** : retirer la dernière liste → Keychain effacé (déjà), table d'URL
   vidée, consentements révoqués (`consent.revokeAll()` déjà). Retirer une liste M3U (non
   dernière) → `purgePlaylist(id)` (favoris/masquées) + retirer son entrée du blob + vider la table
   si elle était active ; révoquer le consentement HTTP de **son hôte** s'il n'est utilisé par
   aucune autre liste (sinon laisser).
10. **Presse-papiers** : ne pas lire le pasteboard automatiquement (bannière iOS « Autoriser le
    collage ») ; coller par l'action utilisateur standard. Ne jamais écrire le lien dans le pasteboard.

## 4. Déviations iOS assumées et pièges

Déviations (idiomes Apple) :
1. Chips Xtream/M3U → `Picker` segmenté.
2. Films/Séries d'une liste M3U : état vide **explicite** (`ContentUnavailableView`) au lieu d'un no-op muet.
3. `timeoutIntervalForRequest` 30 s remplace connect 15 s + read 30 s (URLSession n'a pas de connectTimeout).
4. Id de playlist M3U = UUID persisté (comme l'id local aléatoire Android) alors que l'id Xtream iOS
   reste dérivé (FNV) — ne pas toucher à l'id Xtream (clé d'isolation déjà en base).
5. Tri des chaînes par **nom** (comportement Direct iOS existant) au lieu de l'ordre du fichier.
6. HTTPS-d'abord n'existe **que** pour M3U (la connexion Xtream iOS actuelle demande directement le
   consentement) : **ne pas modifier le flux Xtream** dans ce lot ; l'aligner = autre écart à noter.
7. Pas de `FLAG_SECURE` sur iOS : voir §3.8.

Pièges connus :
- Android : `LoginUiState.toString` masque le lien — équivalent iOS : ne pas laisser un `@Published`
  contenant le lien dans un `print(self)`/`dump` ; vider `m3uLink` au succès et à la fermeture.
- Android : aucune requête VOD/séries/EPG pour M3U — iOS : ne pas oublier `CatalogSyncService` qui
  appelle aujourd'hui **toujours** les 6 endpoints Xtream ; `LiveView.loadInitial` appelle
  `catalogSync.sync()` si le cache est vide ⇒ avec une M3U et sans garde, 6 requêtes Xtream partiraient
  vers l'hôte du M3U (fuite du lien en partie : l'origine) — c'est le risque n°1 du lot.
- iOS : `Playlist` est `Equatable/Hashable` synthétisé ; ajouter `m3uURL` y fait entrer le secret
  dans `==`/`hash` (inoffensif) mais **aussi** dans le `description` synthétisé par défaut →
  implémenter `CustomStringConvertible`/`CustomDebugStringConvertible` explicitement.
- iOS `codemagic-gotchas.md` / CI GitHub `macos-14` : nouveaux fichiers sous `Sources/PeachTVPlus/`
  sont inclus automatiquement par XcodeGen (`sources: path:`) — pas de `project.yml` à toucher ;
  aucune nouvelle dépendance SPM (CryptoKit est système). Les tests : `Tests/PeachTVPlusTests/`
  (les ajouter, pas besoin de les déclarer).
- `pieges-runtime-swiftui.md` : `@Published` mis à jour hors main actor → crash/avertissement ; le
  parsing se fait hors main, la publication d'état **sur le main actor**. Pas de `Task { }` lancée
  depuis `body`. `Picker` segmenté dans un `Form` : fournir `.pickerStyle(.segmented)` dans une
  `Section` sans titre pour éviter l'affichage en ligne.
- Mémoire : ne pas conserver `[M3uEntry]` complets (60 000) après mapping ; la table d'URL suffit
  (dictionnaire ~60 000 × ~100 octets ≈ quelques Mo, acceptable).
- Les logos `tvg-logo` en `http://` : Nuke les charge (ATS ouvert) ; ils passent par `URLGuard`. Ils
  sont mis en cache par Nuke (pas un secret au même titre que le lien, acceptable).
- iPad `NavigationSplitView` : aucune différence.

## 5. Sécurité — points pour l'audit (`red1140-ios-security`)
À soumettre à l'audit (à faire **après** le lot, avant TestFlight) :
1. Aucun chemin n'écrit/ne loge le lien ni une URL de flux (grep manuel : `m3uURL`, `m3uLink`,
   `.absoluteString` sur des URLs M3U, interpolations d'`Error`).
2. Trou `RedactingLogger` (URL non masquées) et extension des 3 règles CI (`m3u` dans les motifs).
3. Hash `channelId` tronqué non salé d'une URL à jeton (stockage GRDB persistant).
4. Politique « consentement HTTP du lien couvre les flux listés » et règle de redirection
   (https→http interdit, http→http autre hôte seulement si consenti).
5. SSRF : une playlist hostile peut lister des URL de flux/logo vers des IP internes (LAN) — côté
   Android le XMLTV a un garde-fou « hôte interne refusé » **mais pas** les flux/logos ; on reste en
   parité (l'utilisateur choisit sa playlist ; lecteur et Nuke ne suivent que http/https). À noter
   comme risque accepté ou à durcir.
6. Backup : le blob Keychain est `ThisDeviceOnly` (pas de migration iCloud/appareil) ; vérifier que
   la base GRDB (logos + noms de chaînes) reste exclue des sauvegardes si c'est déjà la politique.
7. Politique de confidentialité (`docs/privacy-policy.md`) : mentionner le lien M3U comme donnée
   chiffrée au repos, jamais transmise à un tiers.

## 6. Découpage du lot — fichiers iOS à créer / modifier

Chemins relatifs à `PeachTV+_iPhone/`. **Fichiers « à risque » partagés** (vérification de propriété
`rituels.md` R4) signalés par ⚠.

### Nouveaux fichiers (`Sources/PeachTVPlus/`)
| Fichier | « Terminé » veut dire |
|---|---|
| `Model/M3uLink.swift` | `normalize`, `httpsVariant`, `isSecure`, `origin`, `host` purs ; refuse `file:/javascript:/content:/data:/ftp:` et tout caractère de contrôle ; testés. |
| `Networking/M3uParser.swift` | parse selon §2.3 (constantes 60 000 / 8 192 / 200) ; `channelId`/`categoryId` CryptoKit ; aucune E/S ni log ; `M3uEntry.description` masque l'URL ; testés (virgule dans `group-title`, `#EXTGRP`, doublons, schémas refusés, entrée 60 001 ignorée, ligne géante). |
| `Networking/M3uClient.swift` | session éphémère sans cache/cookies/log ; cap 64 Mio + 90 s ; redirections via `M3uRedirectPolicy` ; `M3uError` sans URL ; 0 chaîne ⇒ `emptyPlaylist` ; consentement HTTP vérifié ; testé avec `URLProtocol` factice (2xx, 404, trop gros, redirection https→http refusée, vide). |
| `Networking/M3uStreamTable.swift` | table mémoire thread-safe (§2.5) ; `streamURL(for:)` avec rechargement paresseux, mutex anti-concurrence, délai mini 30 s, `force` ; vidée à la bascule/retrait ; testé. |
| `Tests/PeachTVPlusTests/M3uLinkTests.swift`, `M3uParserTests.swift`, `M3uClientTests.swift`, `M3uSourceTests.swift` | couvrent §2.2–§2.6 ; test « M3U active ⇒ `activeFactory == nil` et zéro appel `player_api` » ; test « blob Keychain ancien (sans `type`) se décode » ; test « le lien n'apparaît dans aucune `description`/log ». |

### Fichiers existants à modifier
| Fichier | Changement / « terminé » |
|---|---|
| `Model/Playlist.swift` | `PlaylistKind`, `m3uURL`, 2ᵉ initialiseur M3U (id UUID), `description` masqué, `displayName` = hôte, helper `originLabel`. Xtream inchangé. |
| `Security/KeychainPlaylistStore.swift` | champs optionnels `type`/`m3uUrl`/`id` ; décodage rétro-compatible ; entrée M3U sans lien ignorée ; `KeychainPlaylistStoreTests` étendu (aller-retour M3U + ancien blob). |
| ⚠ `Networking/XtreamRepository.swift` | `activeCredentials` nil si M3U ; `addM3uPlaylist(link:activate:)` (valide par `M3uClient.fetch`, doublon, `addOrActivate` équivalent, `resetForSourceChange`) ; `removePlaylist` vide la table ; `updatePlaylist` refuse une M3U ; retourne un résultat à 6 cas dont `emptyPlaylist`/`duplicate`. |
| ⚠ `Catalog/CatalogSyncService.swift` | branche M3U (§2.6) ; Xtream inchangé ; garde d'époque ; `lastError` FR sans secret. |
| ⚠ `Storage/CatalogStore.swift` | méthode additive « remplacer le Direct (live) » en transaction ; **aucune migration**. |
| ⚠ `App/AppContainer.swift` | porte `M3uClient` + `M3uStreamTable` ; `liveRequest(for:) async` ; `activeFactory` nil si M3U ; `CredentialsVault.set` exclut M3U ; `removePlaylist` : vider table + révoquer consentement de l'hôte si orphelin. |
| `UI/SessionViewModel.swift` | `addM3u(link:allowCleartext:)` : normalise, HTTPS d'abord, consentement, mappe `M3uError` → messages FR ; vide l'état au succès. |
| `UI/LoginView.swift` | `Picker` segmenté Xtream / M3U (lien), champ lien, aide, alerte de consentement M3U, bouton désactivé si vide. Xtream inchangé. |
| `UI/SettingsView.swift` | ligne M3U (hôte + « M3U (lien) »), pas de swipe « Modifier », toggle HTTP M3U ; `EditPlaylistView` jamais ouverte sur M3U. |
| ⚠ `UI/LiveView.swift` | aucun appel Xtream pour M3U ; EPG vide silencieux ; limite 1000 revue pour M3U ; état « chargement/échec » avec cause. |
| `UI/LivePlayerView.swift`, `UI/FavoritesView.swift`, `UI/SearchView.swift`, `UI/SpeedTestSection.swift` | passent par `container.liveRequest(for:)` (async). `UI/EpgProgrammeRow.swift` : `catchupRequest` reste Xtream (nil pour M3U, déjà nil via `activeFactory`). |
| ⚠ `UI/HomeView.swift`, `UI/MoviesView.swift`, `UI/SeriesListView.swift` | état vide « Cette liste M3U ne contient que des chaînes Direct. » (voir §1.3). `HomeView` n'a normalement pas d'autre changement. |
| ⚠ `UI/SearchView.swift` | (déjà cité) pas de requête VOD/séries ; sections vides gérées. |
| `Security/RedactingLogger.swift` + `Tests/…/RedactingLoggerTests.swift` | filet `redactURLs` (§3.2) + tests. |
| `.github/workflows/ci.yml` | motifs des règles 2 et 3 étendus à `m3u`. |
| `docs/security.md`, `docs/privacy-policy.md`, `docs/ANDROID-DELTAS.md` | une entrée « M3U (lien) v1.23 » + lien vers cette fiche. |

**Non touchés** : `project.yml` (aucune dépendance, aucun Info.plist nouveau), `Download/*`, `Player/*`,
`Cast/*`, `Plex*`, `AppDatabase.swift` (aucune migration GRDB).

Ordre de réalisation conseillé (un seul écrivain à la fois sur les fichiers ⚠) :
1. `M3uLink` + `M3uParser` + tests (pur, risque nul) → 2. `Playlist` + `KeychainPlaylistStore` + tests
(rétro-compat !) → 3. `M3uClient` + `M3uStreamTable` + tests → 4. `XtreamRepository` /
`CatalogSyncService` / `CatalogStore` / `AppContainer` (garde « M3U ⇒ pas d'API Xtream » d'abord) →
5. UI : `LoginView`+`SessionViewModel`, `SettingsView`, `LiveView` + sites de lecture, états vides →
6. `RedactingLogger` + CI + docs.

## 7. Recette

### À valider par la CI (build + tests unitaires, sans appareil)
- Compilation sans nouvelle dépendance ; XcodeGen prend les nouveaux fichiers.
- Tests §6 : `normalize` (liste de cas hostiles), parseur (vecteurs Android : `#EXTINF` avec virgule
  dans `group-title`, `#EXTGRP`, doublons, `rtmp:` ignoré, 60 000 plafonné, ligne > 8 192, BOM),
  ids (`m3u_` + 20 hex, `m3u_g_none`, `m3u_g_` + 12 hex ; vecteur SHA-256 connu), client
  (`URLProtocol` : 200/404/trop gros/redirection https→http refusée/playlist vide ⇒ `emptyPlaylist`),
  Keychain (aller-retour + ancien blob), zéro appel Xtream pour M3U, `description` sans secret.
- Règles `grep` CI 1/2/3 vertes (étendues).

### Recette appareil (utilisateur, lien M3U réel — voir la fiche de test de `red1140-ios-recette`)
1. Ajouter un lien **https** valide → Direct peuplé, catégories = groupes, logos affichés.
2. Lire une chaîne (TS via VLC / HLS via AVPlayer), glissé de chaîne ±, badge 5 s.
3. Lien **http** : https essayé d'abord → alerte de consentement → HTTP fonctionne ; Réglages →
   Sécurité : toggle HTTP de l'hôte ; révoquer puis retenter ⇒ demande à nouveau.
4. Lien invalide (`ftp://…`, `file:///…`, texte) ; lien vers une page HTML / playlist vide ⇒ message
   « aucune chaîne lisible » ; lien mort ⇒ « Impossible de télécharger » ; même lien deux fois ⇒ doublon.
5. Très grande playlist (≥ 30 000 chaînes, si dispo) : temps de synchro, pas de gel de l'UI,
   « Toutes les chaînes » (limite d'affichage), recherche.
6. Favori + chaîne masquée, **tuer et relancer l'app** : le favori se lit (table rechargée au 1er play),
   rien n'est perdu ; avion → message clair, pas de crash.
7. Réglages : nom = hôte, « M3U (lien) », pas de crayon, pas de mot de passe ; basculer
   Xtream ↔ M3U (le catalogue change, favoris/masquées de chaque liste intacts, Films/Séries vides
   avec message sur la M3U) ; retirer la M3U ; retirer la dernière liste ⇒ retour à la connexion.
8. Vérifier visuellement qu'**aucun écran** (Réglages, erreurs, alertes, Diagnostic s'il existe)
   n'affiche le lien ou un jeton ; les journaux de la console Xcode/diagnostic n'en contiennent pas.
9. Lecteur Xtream existant non régressé (login Xtream, EPG, rattrapage, films, séries, téléchargement).
10. AirPlay d'une chaîne M3U (URL telle quelle) ; Cast : se comportera selon le format du flux (limite connue).
