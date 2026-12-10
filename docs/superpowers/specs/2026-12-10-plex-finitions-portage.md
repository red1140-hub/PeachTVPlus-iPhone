# Fiche de portage — Lot D : finitions Plex (Android v1.15 → v1.23) → iOS

> Auteur : `red1140-ios-porteur`, 2026-12-10. **Brief pour le dev iOS : aucun code écrit ici.**
> Source Android (lecture seule) : `mytv-player/` — `data/plex/PlexRepository.kt` (`servers`, `connect`,
> `searchData`, `actorDetail`, `fetchPerson`, `personThumb`, `isAuthError`/`isAccessDenied`,
> `checkStreamAccess`, `libraryEntries`), `PlexApi.kt`, `PlexModels.kt`, `PlexDtos.kt`
> (`PlexRoleDto.tagKey`, `PlexPersonDto`), `ui/plex/PlexActorScreen.kt`, `PlexViewModel.kt`
> (`PlexSort`, `nonAuthMessage`), `ui/search/SearchViewModel.kt` + `SearchScreen.kt`
> (groupes par serveur), `strings.xml` (`actor_*`, `plex_error_*`, `plex_sort_*`), `CLAUDE.md`
> (entrées v1.16, v1.17, v1.18, v1.20, v1.21, v1.22, v1.23).
>
> ⚠ Le `CLAUDE.md` iOS est PÉRIMÉ sur Plex (« aucun écran Plex codé à ce jour ») : **faux**. Cette fiche
> part du code iOS réel (relu le 2026-12-10). Les références `fichier:ligne` sont celles de cette lecture.
> Tout est « à valider par la CI » puis « recette appareil » : rien n'a été compilé ici.

## 0. Résumé

Le module Plex iOS est **déjà large** : onglet Plex + accueil à hubs, bibliothèques paginées avec tri,
fiches film/série (saisons/épisodes), distribution cliquable → titres de l'acteur, recherche live du
serveur actif, téléchargement films + épisodes, lecture direct play + write-back `/:/timeline`,
gestion multi-serveurs (un serveur **actif** à la fois), Keychain, purge loi 25, consentement HTTP.

Sur les 7 items pressentis, **3 sont déjà faits** côté iOS (tri, pagination, téléchargement d'épisodes),
**4 sont de vrais écarts** :

| # | Item | État iOS réel | Écart | Taille | Risque |
|---|---|---|---|---|---|
| 1 | Fiches acteur enrichies (photo, bio, dates, filmographie) | Grille des titres seulement ; photos de distribution souvent vides | **À faire** (+ distribution absente de la fiche série) | M | moyen (hôte tiers) |
| 2 | Recherche multi-serveurs en parallèle | Serveur actif seulement | **À faire** | M | faible |
| 3 | Tri Titre / Date d'ajout / Année | **Fait** (serveur, en bibliothèque) | Défaut = Titre (Android = Date d'ajout) ; filmographie acteur non triée | S | nul |
| 4 | Connexion en parallèle + repli relais | **Absent** : 1 adresse par serveur, relais exclu | **À faire** (gros morceau) | L | élevé (modèle `PlexServer` partagé) |
| 5 | Pagination des grosses bibliothèques | **Fait** (60/page, défilement infini) | Aucun | — | — |
| 6 | Abonné / non-abonné (refus d'accès ≠ jeton expiré) | 403 traité comme « jeton expiré » | **À faire** | S–M | faible |
| 7 | Téléchargement d'épisodes Plex | **Fait** (films + épisodes, résolveur `plex:`) | Aucun (recette seulement) | — | — |

Trouvailles hors liste (à connaître, hors périmètre sauf mention) :
- **Liaison par PIN plex.tv** (Android v1.15 `startLink`/`pollLink`) : absente. iOS = adresse + jeton
  saisis à la main, ou découverte par **jeton de compte** collé (facultatif). → lot **D5** optionnel (§6).
- Photos de distribution : `PlexMapping.path()` ne garde que les chemins relatifs ; or beaucoup de
  `Role.thumb` sont des URL absolues `https://metadata-static.plex.tv/…` → avatar vide aujourd'hui.
- `docs/privacy-policy.md` / `security.md` ne mentionnent pas Plex (Android a mis à jour sa politique
  et les réponses Play Console pour Plex + relais en v1.22) → à compléter (§3.7).
- Registre `/parite` : ligne `src-plex` fausse (iOS « missing ») → corrigée dans cette passe.

### Périmètre du lot D
Items 1, 2, 3 (reliquats), 4, 6. Items 5 et 7 : **aucun code**, recette seulement.

### Hors périmètre
- Liaison PIN (D5, fiche séparée si l'utilisateur la veut).
- Plex « hubs » personnalisés, lecture transcodée/HLS, sous-titres externes, Chromecast des flux Plex.
- Précharger tous les catalogues pour une recherche locale « mots indépendants » (voir déviation §4.2).

### Ordre de réalisation conseillé (sous-lots indépendants, un push chacun)
1. **D1 — Accès refusé + reliquats (S)** : item 6 + défaut de tri + docs/registre. Fondation d'erreurs.
2. **D2 — Fiche acteur enrichie (M)** : item 1 (+ distribution de la fiche série + photos absolues).
3. **D3 — Recherche multi-serveurs (M)** : item 2 (profite du `PlexError.accessDenied` de D1).
4. **D4 — Connexions parallèles + relais (L)**, à scinder **D4a** (modèle + coffre + résolveur pur,
   100 % testable en CI) puis **D4b** (câblage UI/accès actif + garde-fou des téléchargements). En dernier :
   il touche `PlexServer`, le coffre et le garde-fou d'hôte des téléchargements (fichiers partagés).
5. **D5 — Liaison PIN plex.tv (M, optionnel)** : indépendant, à décider avec l'utilisateur.

Pourquoi cet ordre : D1 est petit et débloque des messages justes ; D2 et D3 sont indépendants entre eux
(fichiers disjoints sauf `PlexSearchModel`/`SearchView` pour D3) ; D4 modifie la forme du serveur — on le
fait quand les écrans D2/D3 sont stabilisés, et D3 passe par l'unique point de construction
`PlexActiveAccessFactory.makeProvider` pour que D4 puisse s'y brancher sans retoucher la recherche.

---

## 1. Comportement attendu, écran par écran

### 1.1 Item 1 — Fiche acteur enrichie (D2)

**Android (v1.23)** : dans une fiche film **ou série**, la rangée « distribution » = visages cliquables
(`CastFace`) → `PlexActorScreen` : photo ronde, nom, « Né(e) le <date> (<N> ans) » ou
« Décédé(e) le <date> (à <N> ans) », biographie repliable (« Lire la suite » / « Réduire »), puis
« Dans votre bibliothèque Plex (N) » = grille des films/séries du serveur où l'acteur apparaît (tri
**année décroissante**, plafond 200 par bibliothèque), chaque titre rouvre sa fiche. Vide :
« Aucun film ni série de votre bibliothèque Plex pour cet acteur. »
Sources : filmographie + photo = **serveur Plex de l'utilisateur** ; bio + dates = service
`discover.provider.plex.tv/library/people/<tagKey>` (timeout 6 s, meilleur effort : tout échec → champs omis,
jamais bloquant). La photo vient du rôle (`Role.thumb`) sinon de la fiche personne.

**iOS aujourd'hui** :
- Distribution : `PlexMovieDetailView.swift:435-483` (`castSection`/`castCell`) → `PlexActorTitlesView`
  (`PlexActorTitlesView.swift:72-137`) : **grille de titres seule**, titre de navigation = nom. Aucun
  en-tête (photo/bio/dates).
- **La fiche série n'a pas de distribution** : `PlexProvider.seriesDetail` (`PlexProvider.swift:82-87`)
  ne renvoie ni `cast` ni rôles ; `PlexSeriesDetailView` ne référence aucune distribution.
- `PlexPerson` (`PlexModels.swift:86-93`) : `tagKey` = id de **filtre acteur** (`actor=<id>`, cf.
  `PlexMapping.tagKey`, `PlexMapping.swift:156-163`) ; le champ `tagKey` du JSON (identifiant dans le
  service de métadonnées) **n'est pas décodé** (`TagDTO`, `PlexDTOs.swift:126-132`, n'a pas `tagKey`).
- Photos : `PlexMapping.cast` utilise `path(t.thumb)` (`PlexMapping.swift:73`) qui **rejette** les URL
  absolues ; la vignette passe par `PlexProvider.imageURL` (transcode serveur). Résultat : avatar vide
  quand `Role.thumb` est `https://metadata-static.plex.tv/…`.
- Titres : `PlexProvider.actorTitles` (`PlexProvider.swift:115-132`) = requêtes **séquentielles** par
  bibliothèque, **sans limite ni tri** (Android : parallèle, 200 max, tri année décroissante).

**Comportement cible iOS** (écran `PlexActorTitlesView`, enrichi — garder le nom de type pour ne pas casser
les `NavigationLink` existants ; en-tête au-dessus de la grille, dans le même `ScrollView`) :
- **En-tête** : avatar rond (88 pt iPhone, 120 pt iPad), nom (`.title2`, `Text(verbatim:)`),
  ligne de dates, biographie.
- **Dates** (sans ligne si absentes ; chaînes dans le catalogue `fr`) :
  « Né(e) le %@ (%d ans) » / « Né(e) le %@ » si pas d'âge calculable ; « Décédé(e) le %@ (à %d ans) » /
  « Décédé(e) le %@ ». Décès sans naissance → « Décédé(e) le %@ » sans âge.
- **Biographie** : 5 lignes max repliée, bouton « Lire la suite » / « Réduire » (uniquement si le texte
  dépasse). Sélection de texte non nécessaire. Absente si le service ne répond pas : **aucun message
  d'erreur** (meilleur effort), pas de spinner permanent — un petit `ProgressView` discret à la place de la
  bio pendant ≤ 6 s au plus, puis disparition.
- **Filmographie** : titre de section « Dans ta bibliothèque Plex (N) » (N = nombre de titres) ; grille
  actuelle `PosterGrid` ; tri **année décroissante** (sans année en dernier). États vide/erreur/jeton
  expiré : `PlexStateView(context: .actorTitles)` existant, mais **l'en-tête reste affiché** même si la
  filmographie est vide/en erreur (sauf `tokenExpired`/`noServer` : écran d'état pleine page comme
  aujourd'hui). Texte vide : « Aucun film ni série de ta bibliothèque Plex pour cet acteur. »
- **Fiche série** : ajouter la rangée « Distribution » (même `castCell` à extraire en composant partagé
  `PlexCastRow`) avec navigation vers la même fiche acteur.
- **iPad** : en-tête en deux colonnes (avatar à gauche, texte à droite) à partir de `horizontalSizeClass
  == .regular` ; grille adaptative inchangée.
- **Accessibilité** : avatar `accessibilityHidden` (le nom est lu), bio en un seul élément, bouton
  « Lire la suite » avec libellé explicite.

### 1.2 Item 2 — Recherche multi-serveurs (D3)

**Android (v1.23)** : la recherche globale interroge **tous les serveurs du compte**, 3 en parallèle,
timeout 90 s/serveur, publication progressive ; un serveur injoignable/refusé/lent est ignoré
(journalisé, jamais bloquant) ; résultats **groupés par serveur** (accordéon avec le nom du serveur,
triés par nom, films + séries d'un serveur ensemble).

**iOS aujourd'hui** : `PlexSearchViewModel` (`PlexSearchModel.swift:51-147`) interroge **un** provider
(serveur actif, `AppContainer.plexSearchAccess()` → `plexAccess.access?.searchAccess`,
`AppContainer.swift:98`) via `hubs/search` (live, débouncé 350 ms, ≥ 2 caractères, génération anti-obsolète).
`SearchView` (`SearchView.swift:243-312`) affiche « Plex · Films » / « Plex · Séries » + indicateur
(chargement / jeton expiré / erreur).

**Comportement cible** :
- Si **un seul** serveur enregistré : écran **strictement inchangé** (non-régression).
- Si **≥ 2 serveurs** enregistrés (avec jeton) : une `Section` par serveur, titre
  « Plex · <nom du serveur> » (`Text(verbatim:)`), contenant les films puis les séries de CE serveur
  (icône film/série en tête de rangée pour les distinguer). Ordre des sections : **alphabétique par nom**
  (comme Android), le serveur actif n'est pas privilégié. Une section n'apparaît que si elle a des résultats.
- **Parallélisme** : toutes les requêtes `hubs/search` partent en parallèle (`TaskGroup`), **concurrence
  max 3** ; timeout **10 s par serveur** (déviation §4.2 : la requête est légère, pas un préchargement).
  Publication **progressive** : une section apparaît dès que son serveur répond.
- **Serveur injoignable/refusé/lent** : ignoré silencieusement pour les résultats ; ligne de pied discrète
  « N serveur(s) Plex n'ont pas répondu » (`.footnote`, secondaire) si ≥ 1 échec **et** au moins 1 réussite.
  Si **tous** échouent → l'erreur Plex actuelle (`phase = .error`) ; si **tous** en `tokenExpired` →
  `phase = .tokenExpired` (lien « Corriger »). Un seul `tokenExpired` parmi plusieurs → pied de page
  « Jeton expiré pour <nom du serveur>. Corriger » (lien vers `PlexServersView`).
- Ouvrir un résultat : fiche film/série **de ce serveur** (son provider, son store, son `PlexServer`) →
  distribution/acteur/téléchargement tous scopés à ce serveur. **Les `ratingKey` ne sont pas uniques entre
  serveurs** (bug Android corrigé en v1.23) : l'identité SwiftUI d'une rangée = `serverId + ratingKey`.
- Les téléchargements lancés depuis un résultat utilisent déjà `plex:<serverId>` (`PlexDownloadSource`).
- Débounce, longueur minimale, annulation, génération : conservés.

### 1.3 Item 3 — Tri (reliquats, D1/D2)

**Android** : `PlexSort` TITRE / DATE D'AJOUT / ANNÉE, **défaut = Date d'ajout** (v1.21), tri **client** à
la racine d'une bibliothèque. **iOS** : `PlexSort` (`PlexURLBuilder.swift:3-16`) `titleAsc` / `year` /
`addedAt` appliqué **côté serveur** (`sort=` + pagination), menu dans `PlexLibraryView.swift:196-203`,
**défaut `.titleAsc`** (`PlexLibraryView.swift:32`).
- **Fait** : ne rien recréer. Le tri serveur est la bonne approche avec la pagination (un tri client sur
  une page partielle serait faux).
- Reliquat 1 : passer le **défaut à « Ajout récent »** (`.addedAt`) pour coller à Android v1.21 (valeur
  produit : les nouveautés d'abord). Si l'utilisateur préfère garder A-Z, le consigner dans §4.
- Reliquat 2 : filmographie d'un acteur triée année décroissante (couvert par 1.1).
- Libellés iOS actuels (« Titre (A-Z) », « Année », « Ajout récent ») : conservés.

### 1.4 Item 4 — Connexions en parallèle + repli relais (D4)

**Android** : `servers()` lit `plex.tv/api/v2/resources?includeHttps=1&includeRelay=1`, ne garde que les
connexions **https** (champ `protocol` ET URI en `https://`), les trie **directes d'abord (`.plex.direct`
en tête), relais en dernier**. `connect()` **sonde toutes les connexions en parallèle** (timeout 8 s chacune,
appel `GET /library/sections`) : la **1re directe** qui répond gagne ; une réponse **relais** est gardée
1,5 s pour laisser passer une directe ; si toutes les directes ont échoué, on prend le relais tout de suite ;
401 stoppe tout ; 403/402/451 mémorisé et prime sur un simple timeout. Cas « serveur local seulement » :
message distinct. Avant : séquentiel (~70 s pour 10 connexions).

**iOS aujourd'hui** :
- `PlexServer` = **une seule adresse** (`PlexModels.swift:9-14`). Le coffre persiste une seule adresse
  (`PersistedPlexServer`, `PlexCredentialStore.swift:10-15`).
- La découverte (`PlexTVAPI.discoverServers`, `PlexTVAPI.swift:26-67`) demande **`includeRelay=0`** et
  `PlexMapping.bestConnection` (`PlexMapping.swift:114-125`) **ne retient qu'UNE connexion** (locale >
  directe > relais) **sans la tester**, et accepte aussi `http`.
- Aucune sonde ni repli : si l'adresse retenue est morte → « Serveur injoignable » ; un serveur derrière
  CGNAT/sans redirection de port est **inutilisable** sauf saisie manuelle.
- `PlexServersViewModel.refreshStatus` (`PlexServersView.swift:141-163`) ping déjà tous les serveurs en
  parallèle (avec UNE adresse chacun) : modèle à réutiliser.

**Comportement cible** :
- La découverte (`includeRelay=1`) mémorise **toutes** les connexions candidates du serveur (URI, local,
  relais). Les connexions **http** de la liste restent permises mais passent par le consentement HTTP (voir
  §3.3) ; les **relais** n'acceptent que **https**.
- Au moment de **choisir un serveur découvert** (écran d'ajout) et à chaque **activation / ouverture de
  l'onglet Plex / reprise après échec transport**, un **résolveur** sonde les candidates en parallèle et
  retient la gagnante selon la règle Android : 1re **directe** avec bibliothèques ; relais seulement après
  1,5 s de grâce ou si toutes les directes ont échoué ; timeout 8 s par sonde ; annulation des sondes restantes.
  Préférence supplémentaire iOS : **locale > directe distante > relais** (le réseau local gagne si joignable).
- La gagnante devient `server.address` (donc persistée) ; les autres restent dans `connections`.
- **Messages** : tout refus → `accessDenied` (D1) ; toutes injoignables → message actuel « Serveur
  injoignable » ; serveur sans aucune connexion non locale alors que l'appareil n'est pas sur le même
  réseau → « Serveur Plex trouvé, mais il n'est accessible que sur son réseau local (accès à distance non
  activé). Connecte-toi au même réseau ou active l'accès à distance sur le serveur. » (texte Android
  `plex_error_local_only`, conjugaison tu/vous : suivre la convention iOS en « tu »).
- Écran « Serveurs » : l'indicateur d'état (en ligne/hors ligne) devient « en ligne (direct) » /
  « en ligne (relais — débit limité) » / « hors ligne » ; un serveur manuel (1 seule adresse) se comporte
  comme aujourd'hui.
- Pas de nouvelle fenêtre pour l'utilisateur : tout est transparent, sauf le libellé « relais ».

### 1.5 Item 5 — Pagination des grosses bibliothèques (fait)

**Android** (v1.20→v1.21) : pages de 200 via `X-Plex-Container-Start/Size`, plafond 2 500, chargement de
tout avant d'afficher. **iOS** : `PlexURLBuilder.items(…offset:limit:)` (`PlexURLBuilder.swift:53-61`),
`PlexProvider.libraryPage` (`PlexProvider.swift:67-72`, `rawCount` = éléments bruts), `PlexLibraryViewModel`
(`PlexLibraryView.swift:49-157` : pages de 60, préchargement `prefetchDistance`, dédoublonnage, garde-fou
anti-boucle quand le serveur ignore `Container-Size`, bouton « Réessayer » en pied).
**Aucune action** — supérieur à Android (pas de plafond 2 500). Recette : une bibliothèque de plusieurs
milliers de titres (§7).

### 1.6 Item 6 — Abonné / non-abonné Plex : refus d'accès ≠ jeton expiré (D1)

**Android (v1.22)** : `isAuthError` = jeton absent ou **401** (un 401/403 de **plex.tv** compte aussi) →
« Session Plex expirée. Reliez votre compte » + action de reliaison. `isAccessDenied` = **403/402/451
d'un SERVEUR** (streaming distant exigeant Plex Pass / Remote Watch Pass, ou bibliothèque non autorisée) →
« Accès refusé par le serveur Plex. Le streaming à distance peut exiger un abonnement Plex (Plex Pass /
Remote Watch Pass), ou l'accès à cette bibliothèque n'est pas autorisé. » **sans** proposer de relier.
`connect()` essaie les autres connexions après un 403. Une sonde `checkStreamAccess` (GET `Range:
bytes=0-0`, 6 s) **avant** de lancer le lecteur détecte 401/403/402/451 et évite l'écran de lecture qui
tourne puis échoue.

**iOS aujourd'hui** : `PlexAPI.send` (`PlexAPI.swift:158-164`) : **401 ET 403 → `PlexError.tokenExpired`**.
Conséquences : un utilisateur non abonné reçoit « Le jeton Plex est expiré… Corrige-le » et un bouton
« Corriger/Reconnecter » qui **ne peut rien résoudre**. À la lecture, `PlaybackError` produit un
`accessDenied` générique « abo expiré / non autorisé » (`PlaybackError.swift:47-48`), pensé pour Xtream.

**Comportement cible** :
- Nouveau cas d'erreur `PlexError.accessDenied(Int)` (403/402/451 renvoyés par un **serveur**) ;
  **401 reste `tokenExpired`** ; plex.tv (`PlexTVAPI`) : 401 **et** 403 restent `tokenExpired`.
- Message (`frenchMessage`) : « Accès refusé par le serveur Plex. Le streaming à distance peut exiger un
  abonnement Plex (Plex Pass / Remote Watch Pass), ou l'accès à cette bibliothèque n'est pas autorisé. »
  — **sans** aucun bouton « Corriger/Reconnecter » ; seulement « Réessayer » (comportement `.error(String)`).
- Accueil Plex, bibliothèque, fiches, acteur, recherche, écran Serveurs : `accessDenied` → `.error(message)`
  (jamais `.tokenExpired`). Recherche multi-serveur : un serveur refusé = « n'a pas répondu ».
- Lecture/téléchargement : si `PlexProvider`/fiche reçoit `accessDenied` en résolvant la partie → même
  message dans l'alerte (le téléchargement ne démarre pas).
- **Sonde de flux (optionnelle, S)** : avant d'ouvrir le lecteur pour un flux **Plex**, `GET` de l'URL de
  lecture avec `Range: bytes=0-0` (timeout 6 s, même consentement HTTP que `send`, mêmes gardes de
  redirection) ; 401 → `tokenExpired`, 403/402/451 → `accessDenied` ; **tout autre résultat (2xx/206, 404,
  timeout, réseau) = on laisse le lecteur trancher** (la sonde ne bloque jamais à tort). Même réponse
  qu'Android. À livrer seulement si la recette montre un écran de lecture qui tourne puis échoue.
- Écran Serveurs : `ping` qui reçoit 403 doit afficher « accès refusé » (pas « hors ligne »).

---

## 2. Équivalences Kotlin → Swift

| Android | iOS (cible) |
|---|---|
| `PlexRepository.fetchPerson` + `PlexPersonDto` | `PlexPeopleAPI` (nouveau) : `func person(tagKey:accountToken:) async -> PlexPersonProfile?` ; `PlexPersonProfile {name, thumbURL?, summary?, birthday?, deathday?}` ; DTO `Decodable` **lossy** (comme `MediaContainerDTO`) |
| `PERSON_KEY` `^[A-Za-z0-9_-]{1,64}$` | `PlexPeopleAPI.isValidTagKey(_:)` (pur, testé) |
| `isoDateOrNull` + `Calendar` | `PlexPersonDates.parse(_:)` : exactement `^\d{4}-\d{2}-\d{2}$` (10 premiers caractères), `Calendar(identifier: .gregorian)` **fuseau UTC** ; `age(born:at:)` pur ; format d'affichage `DateFormatter` `fr_FR`, `dateStyle = .long`, **`timeZone = UTC`** |
| `personThumb` (https + domaine `plex.tv`, sans token) | `PlexRemoteImagePolicy.accept(_ urlString:) -> URL?` : `https`, pas de `userinfo`, hôte `plex.tv` ou `*.plex.tv`, port absent ou 443 ; sinon `nil` |
| `PlexRoleDto.tagKey` | `TagDTO.tagKey: String?` ; `PlexPerson.metadataKey: String?` (nouveau champ **avec valeur par défaut** pour ne pas casser les `init` des tests) ; `thumbPath` reste chemin relatif ; nouveau `PlexPerson.remoteThumb: URL?` (via `PlexRemoteImagePolicy`) |
| `actorCredits` (async + `awaitAll`, 200 max, tri année) | `PlexProvider.actorTitles` : `withTaskGroup` par bibliothèque, `X-Plex-Container-Size=200`, tri année décroissante après fusion/dédoublonnage |
| `PlexServerSearch` / `searchData(onServerLoaded)` | `PlexMultiServerSearch` (nouveau, `UI/Plex/PlexMultiServerSearch.swift`) : `struct PlexServerResults {server, detail, movies, shows, failure?}` ; publication progressive via `AsyncStream<PlexServerResults>` ou callback `@MainActor` |
| `Semaphore(3)` + `withPermit` | `withTaskGroup` avec fenêtre glissante de 3 tâches (ajouter la suivante à chaque `next()`), **pas** de `DispatchSemaphore` dans `async` |
| `withTimeoutOrNull(ms)` | helper `withTimeout(_:operation:)` (`TaskGroup` course sonde/`Task.sleep`, annule la perdante) ; jamais d'attente bloquante |
| `PlexRepository.connect` (canal + grâce relais) | `PlexConnectionResolver` (nouveau, `Networking/Plex/`) : `func resolve(server:token:probe:) async -> PlexConnectionResolution` ; `probe` injectable (`(URL) async throws -> Void`) pour tester sans réseau ; logique de décision **pure** (`PlexConnectionPlan`) séparée de l'I/O |
| `PlexServer.connections/relayConnections` | `PlexServer.connections: [PlexConnection]` (`{url, isLocal, isRelay}`) avec **défaut `[]`** (init existants intacts) ; `address` = connexion courante |
| `PlexAuthException` / `isAuthError` / `isAccessDenied` | `PlexError.tokenExpired` / `PlexError.accessDenied(Int)` + helpers `isAuthError`, `isAccessDenied` |
| `checkStreamAccess` | `PlexAPI.probeStream(url:)` (optionnel) → `PlexStreamAccess {ok, denied, auth}` |
| `RedactingHttpLogger` / `DiagnosticLog.describe` | `RedactingLogger.error("Plex: …code HTTP/type d'erreur…")` ; jamais d'URL, de nom de serveur, de jeton, de contenu serveur |
| `hiltViewModel(key = clientIdentifier+ratingKey)` | identité `serverId + ratingKey` dans `ForEach`/`NavigationLink` (SwiftUI `Identifiable`) |

---

## 3. Sécurité et confidentialité (Plex = secrets)

1. **Jeton `X-Plex-Token` = secret.** Jamais journalisé autrement que par `RedactingLogger` — **confirmé** :
   `RedactingLogger.swift:23` masque `X-Plex-Token=…` (query) et `:25` masque la forme en-tête
   `X-Plex-Token: …` / `=` ; tests : `RedactingLoggerTests.swift` (4 occurrences). Règle supplémentaire pour
   le lot : **aucune interpolation d'URL ou d'erreur brute** dans un log ou un message UI (utiliser un code
   HTTP ou un type) ; `PlexAPI.shortReason` sert de modèle. Jamais persisté hors Keychain
   (`PlexCredentialStore`, `ThisDeviceOnly`) ; la nouvelle liste `connections` est **sans jeton** (URL
   nues, comme `address` aujourd'hui).
2. **Fichier GRDB** : `catalogue.sqlite` (+ `-wal/-shm/-journal`) est en
   `FileProtectionType.completeUntilFirstUserAuthentication` (`Security/DatabaseFileProtection`, appelé par
   `AppDatabase.openProtectedQueue`) parce que `resumeData` des téléchargements peut contenir le jeton.
   **Ce lot n'ajoute aucune donnée Plex en base** ; ne pas déplacer `connections`/biographies vers GRDB.
3. **Consentement HTTP par serveur** (`CleartextConsent`, `PlaybackConsentGuard`) : à respecter pour toute
   nouvelle requête vers un serveur (sonde de connexion, sonde de flux, recherche multi-serveurs) :
   passer par `consent.maySendCredentials(to:)` **avant l'envoi** (comme `PlexAPI.send`,
   `PlexAPI.swift:138`) ; une connexion `http` sans consentement est **sautée** par le résolveur (jamais de
   demande de consentement automatique pendant une sonde ; le consentement ne se crée que dans l'écran
   d'ajout). Les connexions **relais** : https uniquement. Les consentements sont par **hôte** : à
   l'ajout de nouvelles connexions `http` pour un même serveur, la purge (`PlexDataPurge.consentHosts`,
   `hostIsShared`) doit considérer **tous les hôtes de `connections`**, pas seulement `address`.
4. **`discover.provider.plex.tv` = hôte externe tiers (D2).**
   - **Quoi envoyer** : `GET https://discover.provider.plex.tv/library/people/<tagKey>` uniquement.
     En-têtes : `Accept: application/json`, `X-Plex-Client-Identifier` (UUID d'appareil déjà envoyé à
     plex.tv par `PlexTVAPI`), `X-Plex-Token`. **Rien d'autre** : ni email, ni nom d'utilisateur, ni nom de
     serveur, ni titre regardé, ni liste de la bibliothèque, ni adresse du serveur.
   - **Quel jeton** (décision à confirmer, voir §5 Q1) : le **jeton de compte plex.tv** — celui
     que l'utilisateur a choisi de mémoriser (`PlexCredentialStore.plexAccountToken`, case « Mémoriser »
     **désactivée par défaut**). **Ne jamais envoyer le jeton d'accès d'un serveur** à cet hôte (il est
     scopé au serveur). Sans jeton de compte mémorisé : **pas d'appel** → la fiche acteur affiche photo +
     filmographie seulement (dégradation propre, sans erreur). Ajouter sous la case « Mémoriser » le texte :
     « Sert aussi à afficher la biographie des acteurs (service de métadonnées Plex). »
   - **Allowlist** : schéma `https` uniquement ; hôte **exactement** `discover.provider.plex.tv` (constante,
     jamais construit depuis une réponse serveur) ; `tagKey` validé par `^[A-Za-z0-9_-]{1,64}$` avant
     toute requête (anti-injection de chemin/paramètres : le `tagKey` vient d'un serveur potentiellement
     hostile) ; **redirections refusées** hors même hôte (réutiliser `PlexRedirectGuard`,
     `PlexImageLoader.swift:14-32`) ; session `PlexSession.uncached` (pas de cache disque : la
     réponse n'est pas un secret mais l'en-tête de requête l'est) ; **aucun `TrustAll`**, aucun
     contournement ATS spécifique (règle CI).
   - **Bornes** : timeout 6 s ; réponse ≤ 256 Kio ; biographie tronquée à 4 000 caractères ; dates
     strictement `yyyy-MM-dd`, sinon ignorées ; toute chaîne affichée via `Text(verbatim:)`
     (contenu tiers = hostile, jamais interprété/Markdown) ; `thumb` : seulement via
     `PlexRemoteImagePolicy` (https, `plex.tv`/`*.plex.tv`), **chargé sans jeton** (le jeton ne doit
     JAMAIS être ajouté à une URL d'image distante ; `PlexImageLoader` n'ajoute rien lui-même — le jeton
     n'existe que dans les URL construites par `PlexURLBuilder`).
   - **Cache** : biographie en **mémoire seulement** pour la durée de l'écran (ou `NSCache` borné vidé par
     `PlexActiveAccessModel.refresh`/purge) ; **aucune persistance** (ni UserDefaults, ni disque, ni GRDB).
     `purgeAllPlexData` doit vider ce cache.
   - **Journal** : au plus « Plex: bio acteur indisponible (code N) » ; jamais le `tagKey`, ni le nom.
   - **Politique de confidentialité** (obligatoire avant TestFlight public / App Store) : documenter que
     l'ouverture d'une fiche acteur envoie l'identifiant de la personne + le jeton de compte Plex au service
     de métadonnées de Plex (même fournisseur que plex.tv), et que le relais Plex peut transporter le flux.
     `docs/privacy-policy.md` ne mentionne pas Plex aujourd'hui.
5. **Données hostiles** : titres, rôles, bios, noms de serveur, `tagKey`, chemins `thumb` — affichés, jamais
   interprétés ; chemins d'image relatifs uniquement (`PlexMapping.path`), URL absolues seulement via la
   politique §3.4 ; `ratingKey`/`tagKey` encodés par `PlexURLBuilder` (jamais concaténés à la main).
6. **Relais (D4)** : le trafic passe par l'infrastructure Plex (débit bridé, https). Les URI de relais ne
   sont acceptées qu'en `https`, et le **jeton ne suit jamais une redirection** vers un autre hôte
   (`PlexRedirectGuard`, déjà en place pour les images ; **à appliquer aussi** aux requêtes API de sonde).
7. **Politique/registre** : mettre à jour `docs/privacy-policy.md` (Plex, plex.tv, service de métadonnées,
   relais), `docs/security.md`, et la ligne CLAUDE.md « Plex — module » (périmée).

---

## 4. Déviations iOS assumées et pièges

### 4.1 Déviations assumées
1. **Tri côté serveur** (pas côté client comme Android) — nécessaire avec la pagination. Défaut : voir §1.3.
2. **Recherche = requête live `hubs/search` par serveur**, pas de préchargement de toutes les bibliothèques
   (Android préchargeait tout en mémoire avec mots indépendants). Raison : coût mémoire/réseau, tokens en
   mémoire, durée (jusqu'à 90 s/serveur côté Android). Conséquence : pas de « mots indépendants » exacts
   (la recherche est celle du serveur) et un nombre de résultats par serveur borné par le serveur. Timeout
   10 s au lieu de 90 s. À consigner dans `docs/ANDROID-DELTAS.md`.
3. **Jeton de compte uniquement** pour le service de métadonnées, et **opt-in** (Android utilise
   systématiquement son unique jeton). Raison : iOS gère des jetons **par serveur** et le jeton de compte
   est facultatif ; on n'envoie jamais un jeton de serveur à un hôte tiers.
4. **Connexions `http` conservées** dans la liste (Android les filtre : https seulement) car iOS supporte
   les serveurs locaux en HTTP **sous consentement** ; elles ne sont sondées que si le consentement existe.
5. **Pas de plafond de 2 500** par bibliothèque (défilement infini).
6. Tutoiement dans les chaînes iOS (« ta bibliothèque ») au lieu du vouvoiement Android.

### 4.2 Pièges
- **Fuseau des dates de naissance** : `yyyy-MM-dd` interprété en fuseau local peut afficher la veille
  (Québec = UTC−5) → parser **et** formater en UTC, âge calculé en UTC.
- **Boucle `tokenExpired`** : un `403` mal classé redirige l'utilisateur vers « Corriger » en boucle (cause
  de l'item 6). Tester explicitement 401 vs 403 vs 402 vs 451.
- **Garde-fou d'hôte des téléchargements** : `PlexDownloadSource.resolve` (`DownloadURLResolving.swift:49-60`)
  exige que l'hôte/port/schéma de l'URL persistée **égalent** `server.address`. Dès que `address` peut
  changer (direct ↔ relais, D4), une reprise de téléchargement ne résout plus → échec. **Piège majeur de
  D4** : le garde-fou doit accepter tout hôte de `server.connections` (jamais un hôte arbitraire) ;
  `maskedURL` persistées sont conservées telles quelles. Même vérification pour `PlexDataPurge`.
- **`PlexServer` est `Equatable` et partagé partout** (accueil, bibliothèque, tests `PlexFixtures`) : toute
  nouvelle propriété avec valeur par défaut ; décoder `PersistedPlexServer` **en mode additif** (champ
  optionnel `connections`), sinon les serveurs déjà enregistrés des testeurs sont **perdus**
  (`loadState` réinitialise le blob corrompu, `PlexCredentialStore.swift:150-156`) — leçon « migrations non
  destructives » du CLAUDE.md.
- **`PlexActiveAccessFactory.make` est synchrone et pur** (`PlexActiveAccess.swift:37-44`) : y insérer une
  sonde réseau le bloquerait. La résolution doit rester **asynchrone**, hors de `make`, puis mettre à jour
  l'adresse persistée et poster `plexActiveServerDidChange` (déjà écouté, `epoch++`).
- **`NSLock.lock()` interdit en contexte `async`** (note `PlexProvider.swift:173`) : sections synchrones
  seulement ; aucune attente bloquante dans un `TaskGroup`.
- **Annulation** : une sonde annulée ne doit **pas** être comptée comme échec ni journalisée ; utiliser
  `try Task.checkCancellation()`/`catch is CancellationError` comme dans `PlexSearchViewModel`.
- **`ratingKey` non uniques entre serveurs** : clés d'identité, caches images (`NSURL` contient l'hôte → ok),
  `downloadKey` (déjà préfixé serveur).
- **Réponses `Role.thumb` absolues** : ne pas les passer à `PlexProvider.imageURL(path:)` (transcode) ;
  les charger telles quelles via la politique §3.4.
- **Local Network** : les sondes vers adresses privées déclenchent l'alerte de permission réseau local ;
  ne sonder que des connexions déjà connues et jamais à l'ouverture de l'app sans serveur Plex.
- **Simulateur vs appareil** : CI = simulateur ; ni le relais, ni l'accès distant, ni le réseau local ne
  sont vérifiables en CI.
- Renvois : `codemagic-gotchas.md` (nouveaux fichiers = XcodeGen les prend ; pas de dépendance ajoutée ;
  `String(localized:)` + catalogue `fr`), `pieges-runtime-swiftui.md` (`@StateObject` dans une `NavigationLink`
  destination, `task(id:)` pour relancer sur `epoch`, `Text(verbatim:)`).

---

## 5. Points d'audit (à trancher / vérifier par l'équipe)

- **Q1 (décision utilisateur)** — Jeton envoyé à `discover.provider.plex.tv` : (a) jeton de compte
  mémorisé seulement (recommandé, §3.4) ; (b) jeton d'accès du serveur actif en repli ; (c) pas
  d'enrichissement. **À confirmer sur appareil** : l'endpoint accepte-t-il un jeton de serveur ? (non
  vérifiable ici). Si (b), la politique de confidentialité doit le dire et l'audit sécurité doit valider.
- **Q2** — Défaut de tri : Date d'ajout (Android) vs A-Z (iOS actuel).
- **Q3** — Affichage « Plex · <serveur> » : une section par serveur (recommandé) vs accordéon.
- **Q4** — Garde-fou d'hôte des téléchargements (§4.2) : revue sécurité obligatoire avant merge.
- **Q5** — Sonde de flux Plex : livrer d'emblée ou seulement après retour de recette ?
- Vérifier que `RedactingLoggerTests` couvre bien `X-Plex-Token` en en-tête (4 cas présents, relire).
- Vérifier la règle CI `grep` « pas d'URL/secret logué » sur les nouveaux fichiers.
- Vérifier qu'aucun nouveau `UserDefaults` ne stocke de donnée Plex (règle CI identifiants).
- Vérifier que `purgeAllPlexData`/`wipePlexIdentityAndCaches` couvre : cache biographies, liste
  `connections`, consentements des **hôtes de toutes les connexions**.

---

## 6. Découpage fichier par fichier (un-seul-écrivain, dans cet ordre)

Chemins sous `Sources/PeachTVPlus/`. ⚠ = fichier partagé « à risque » (vérification de propriété R4).
Aucune nouvelle dépendance SPM ⇒ `project.yml` **non touché** (XcodeGen prend les nouveaux fichiers).

### D1 — Accès refusé + reliquats (S) — écrivain : `red1140-ios-dev`
| Fichier | Action | « Terminé » = |
|---|---|---|
| `Networking/Plex/PlexAPI.swift` | modifier : `PlexError.accessDenied(Int)` + `frenchMessage` ; `send` : 401→`tokenExpired`, 403/402/451→`accessDenied(code)` | tests : chaque code → bon cas ; pas d'URL dans le message |
| `Networking/Plex/PlexTVAPI.swift` | inchangé en comportement (401/403→`tokenExpired`), commentaire | test existant vert |
| `UI/Plex/PlexHomeView.swift`, `PlexLibraryView.swift` (`phase(for:)` l.159-164), `PlexMovieDetailView.swift`, `PlexSeriesDetailView.swift`, `PlexActorTitlesView.swift`, `PlexSearchModel.swift`, `PlexServersView.swift` | modifier : `accessDenied` → `.error(message)` (pas `.tokenExpired`) ; `ping` 403 → « accès refusé » | un test VM par écran : `accessDenied` ⇒ `phase == .error(…)` et pas d'action « Corriger » |
| `UI/Plex/PlexStateViews.swift` | vérifier que `.error` n'offre que « Réessayer » | rendu inchangé |
| `UI/Plex/PlexLibraryView.swift:32` | défaut `sort = .addedAt` (si Q2 = Date d'ajout) | test du défaut |
| `Networking/Plex/PlexAPI.swift` (optionnel) | `probeStream(url:)` + usage dans `PlexPlayback.swift` | seulement si retenu (§5 Q5) |
| `Tests/…/PlexAPITests.swift`, `PlexLibraryViewModelTests.swift`, … | ajouter | CI verte |
| `CLAUDE.md` (iOS), `docs/ANDROID-DELTAS.md` | corriger l'état Plex périmé ; consigner §4.1 | relu |

### D2 — Fiche acteur enrichie (M) — écrivain : `red1140-ios-dev` (+ revue `red1140-ios-security`)
| Fichier | Action | « Terminé » = |
|---|---|---|
| `Networking/Plex/PlexDTOs.swift` | `TagDTO.tagKey`; DTO personne (`PlexPersonDTO`, enveloppe `MediaContainer.Metadata[0]` : `title`, `thumb`, `summary`, `birthday`, `deathday`), décodage lossy | tests de décodage (JSON complet, partiel, vide, champs typés bizarres) |
| `Model/Plex/PlexModels.swift` | `PlexPerson.metadataKey: String? = nil`, `remoteThumb: URL? = nil` ; nouveau `PlexPersonProfile` | tests `PlexMappingTests` existants inchangés |
| `Networking/Plex/PlexMapping.swift` | `cast(_:)` : renseigner `metadataKey`, `remoteThumb` (via `PlexRemoteImagePolicy`) | tests : `Role.thumb` relatif/absolu plex.tv/absolu autre hôte (refusé) |
| `Networking/Plex/PlexRemoteImagePolicy.swift` | **créer** | table de cas : `https://metadata-static.plex.tv/…` ok ; `http://…` non ; `https://evil.com/plex.tv` non ; `https://plex.tv.evil.com` non ; `userinfo@` non |
| `Networking/Plex/PlexPeopleAPI.swift` | **créer** : appel §3.4, `tagKey` validé, garde de redirection, bornes, `PlexSession.uncached` | tests avec `URLProtocol` : en-têtes exacts (pas d'autre en-tête), hôte exact, refus redirection, taille max, 404/401 → `nil` |
| `UI/Plex/PlexPersonDates.swift` | **créer** : parse/âge/format UTC | tests : 1er janvier, bissextile, décès, date invalide, fuseau |
| `Media/PlexProvider.swift` | `actorTitles` parallèle + 200 max + tri année ; `seriesDetail` renvoie aussi `cast` ; `personProfile(_:)` (utilise le jeton de COMPTE fourni, jamais celui du serveur) | tests : tri, dédoublonnage, `tokenExpired` remonté, une bibliothèque en panne ignorée |
| `UI/Plex/PlexActorTitlesView.swift` | en-tête photo/dates/bio + sections §1.1 ; `PlexActorSource` étendu (`personProfile`) | VM testé : bio indisponible ⇒ pas d'erreur ; filmographie vide ⇒ en-tête + texte vide |
| `UI/Plex/PlexCastRow.swift` | **créer** (extrait de `PlexMovieDetailView.castSection/castCell`, l.435-483) | rendu inchangé côté film |
| `UI/Plex/PlexMovieDetailView.swift` ⚠ (partagé film), `PlexSeriesDetailView.swift` ⚠ | utiliser `PlexCastRow` ; fiche série : distribution | tests VM : `cast` série chargé |
| `UI/Plex/PlexConnectView.swift` | texte sous la case « Mémoriser le jeton du compte » | libellé présent |
| `App/PlexActiveAccess.swift` / `App/AppContainer.swift` ⚠ | exposer le jeton de compte (lecture Keychain à la demande, pas stocké dans le VM) et vider le cache bio à la purge | test purge |
| `docs/privacy-policy.md`, `docs/security.md` | §3.7 | relus |

### D3 — Recherche multi-serveurs (M) — écrivain : `red1140-ios-dev`
| Fichier | Action | « Terminé » = |
|---|---|---|
| `UI/Plex/PlexMultiServerSearch.swift` | **créer** : fenêtre de 3, timeout 10 s, progressif, tri par nom de serveur | tests (sources factices) : 1 serveur, 3 serveurs dont 1 lent / 1 refusé / 1 `tokenExpired`, annulation, tri |
| `UI/Plex/PlexSearchModel.swift` | `PlexSearchAccess` : liste de `PlexServerSearchAccess {server, search, detail}` (rétro-compatible : init actuel = 1 serveur) ; VM : résultats par serveur, `failedCount`, génération conservée | tests existants `SearchPlexTests` verts + nouveaux |
| `App/AppContainer.swift` ⚠ | `plexSearchAccess()` : un provider par serveur enregistré **avec jeton**, via `PlexActiveAccessFactory.makeProvider` (point unique) ; pas de nouveau singleton | un serveur ⇒ comportement actuel |
| `UI/SearchView.swift` ⚠ (partagé Xtream/Plex) | sections par serveur (§1.2), pied « N n'ont pas répondu » ; **ne pas toucher** aux sections Xtream (l.215-236) | rendu 1 serveur identique |
| `UI/MainShell.swift` ⚠ | seulement si la signature change | — |
| `Tests/…/SearchPlexTests.swift` | étendre | CI verte |

### D4a — Modèle + coffre + résolveur pur (L, CI seule) — écrivain : `red1140-ios-media` (réseau/DL) + `red1140-ios-security` (revue)
| Fichier | Action | « Terminé » = |
|---|---|---|
| `Model/Plex/PlexModels.swift` ⚠ | `PlexConnection`, `PlexServer.connections: [PlexConnection] = []` | tous les tests existants compilent sans modif |
| `Security/PlexCredentialStore.swift` ⚠ | `PersistedPlexServer.connections: [PersistedConnection]?` **optionnel** ; `updateAddress(serverId:to:)` ; lecture d'un blob ancien OK | test : blob v1 sans `connections` se relit sans perte ; jeton jamais dans le blob |
| `Networking/Plex/PlexDTOs.swift`, `PlexMapping.swift` | `ConnectionDTO.protocol`; `servers(_:)` renseigne `connections` (toutes, triées : locale > directe `.plex.direct` > autre directe > relais ; relais https seulement) ; `bestConnection` conservée comme valeur initiale de `address` | tests : tri, filtrage relais http, doublons |
| `Networking/Plex/PlexTVAPI.swift` | `includeRelay=1` | test URL de requête |
| `Networking/Plex/PlexConnectionResolver.swift` | **créer** : `PlexConnectionPlan` pur (règle 1re directe / grâce relais 1,5 s / timeout 8 s / 401 stop / 403 mémorisé) + exécuteur I/O avec `probe` injecté ; consentement HTTP avant sonde ; garde de redirection | tests du plan pur : table de scénarios (directe rapide, directe lente + relais rapide, toutes mortes sauf relais, 401, 403+timeout, annulation) ; aucun test réseau réel |

### D4b — Câblage (M) — écrivain : `red1140-ios-dev`, **après D4a verte**
| Fichier | Action | « Terminé » = |
|---|---|---|
| `UI/Plex/PlexConnectView.swift` | `selectDiscovered` : résoudre avant d'enregistrer ; message « réseau local seulement » | VM testé avec backend factice |
| `UI/Plex/PlexServersView.swift` | `refreshStatus` : état direct/relais/hors ligne ; reconnexion | VM testé |
| `App/PlexActiveAccess.swift` ⚠ / `App/AppContainer.swift` ⚠ | `PlexActiveAccessModel.refresh` : étape asynchrone de résolution + `updateAddress` + `epoch++` ; repli unique sur échec transport | pas de sonde dans `make` (synchrone) |
| `Download/DownloadURLResolving.swift` ⚠ (propriété `red1140-ios-media`) | garde-fou d'hôte : accepter tout hôte de `server.connections` | tests `PlexDownloadTests` : reprise après changement d'adresse OK ; hôte étranger refusé ; jeton jamais vers un autre hôte |
| `App/PlexActiveAccess.swift` (`PlexDataPurge`) | consentements de toutes les connexions | test `hostIsShared` multi-connexions |

### D5 (optionnel) — Liaison PIN plex.tv (M)
`POST plex.tv/api/v2/pins` (non « strong ») → afficher le code + lien `plex.tv/link` → sondage `GET /pins/<id>` (≈ 2 min) → `authToken` en Keychain (`plexAccountToken`) → découverte automatique. Hors lot tant que non demandé.

### Fichiers partagés « à risque » touchés par le lot (R4)
`AppContainer`, `SearchView`, `MainShell` (si signature), `PlexModels`, `PlexCredentialStore`,
`PlexActiveAccess`, `PlexMovieDetailView`, `PlexSeriesDetailView`, `DownloadURLResolving`.
**Non touchés** : `HomeView`, `CatalogStore`, `project.yml`.

---

## 7. Découpage CI vs recette appareil

### À valider par la CI (build + tests simulateur)
- Compilation de tous les nouveaux types ; **exhaustivité des `switch` sur `PlexError`** (nouveau cas) —
  risque de rouge Codemagic/GitHub si un `switch` n'a pas de `default`.
- Tests purs : `PlexError` 401/403/402/451 ; `PlexRemoteImagePolicy` ; `PlexPeopleAPI` (URLProtocol,
  hôte/en-têtes/redirection/taille) ; `PlexPersonDates` (UTC, âge) ; décodage lossy des DTOs ;
  `PlexConnectionPlan` (table de scénarios) ; migration additive du coffre ; recherche multi-serveurs
  (sources factices : parallélisme borné à 3, timeout, ordre, progressivité, annulation) ; garde-fou
  d'hôte des téléchargements ; purge (cache bio, hôtes multiples) ; `RedactingLogger` n'expose pas le jeton.
- Règles CI `grep` : pas de `TrustAll`, pas d'URL/secret logué, pas de `UserDefaults` pour des secrets.

### Recette appareil (utilisateur) — numérotée
1. **Acteur, film** : Plex → film → distribution → un acteur connu : photo, « Né(e) le … (N ans) » exact
   (vérifier la date vs une source ; test du fuseau : date autour du 1er du mois), bio repliée +
   « Lire la suite », filmographie triée année décroissante.
2. **Acteur, série** : la fiche série affiche maintenant la distribution et ouvre la même fiche.
3. **Photos** : les avatars de distribution apparaissent (URL `metadata-static.plex.tv` incluses).
4. **Sans jeton de compte mémorisé** : la fiche acteur s'ouvre sans bio ni erreur ; avec jeton mémorisé : bio présente.
5. **Hors ligne / mode avion** sur la fiche acteur : pas d'erreur bloquante pour la bio.
6. **Multi-serveurs** (≥ 2 serveurs enregistrés dont un éteint) : recherche d'un titre commun → sections
   par serveur, apparition progressive, pied « 1 serveur n'a pas répondu » ; ouvrir un résultat du serveur
   non actif → fiche/lecture/téléchargement corrects pour CE serveur.
7. **Un seul serveur** : la recherche est identique à avant.
8. **Non-abonné** : compte sans Plex Pass en accès distant → message « Accès refusé… Plex Pass / Remote
   Watch Pass », **sans** bouton « Corriger » ; jeton volontairement faux → « Jeton Plex expiré » + « Corriger ».
9. **Relais** : serveur distant derrière CGNAT / sans redirection de port : connexion réussie via relais,
   libellé « relais » dans Serveurs ; avec le serveur joignable en direct → directe retenue ; temps de
   connexion raisonnable (≪ 70 s) avec plusieurs connexions mortes.
10. **Réseau local** : à la maison, la connexion locale est retenue ; hors maison, bascule distante/relais ;
    alerte « Réseau local » iOS acceptée une seule fois.
11. **Téléchargement après changement de connexion** (D4) : lancer un téléchargement, couper/rétablir le
    Wi-Fi (direct ↔ relais) → reprise sans erreur, fichier lisible hors ligne.
12. **Items déjà faits (non-régression)** : bibliothèque de plusieurs milliers de titres (défilement infini,
    tri Titre/Année/Ajout, défaut « Ajout récent ») ; téléchargement d'un film **et** d'un épisode Plex,
    lecture hors ligne, suppression, retrait du serveur ⇒ téléchargements `plex:` purgés.
13. **Loi 25** : « Effacer les données Plex » ⇒ serveurs, jetons, consentements HTTP (tous les hôtes),
    téléchargements `plex:`, cache bio effacés ; relancer : aucun serveur, aucune bio en cache.
14. **Confidentialité** : (si outil de capture réseau disponible, ex. proxy sur l'ordinateur) vérifier
    que la requête vers `discover.provider.plex.tv` ne contient que le chemin `/library/people/<id>` et les
    en-têtes listés §3.4 ; aucun appel de ce type sans jeton de compte mémorisé.
15. **iPad** : en-tête acteur sur deux colonnes, grilles adaptatives, recherche par serveur lisible.
