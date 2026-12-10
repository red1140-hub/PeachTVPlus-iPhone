# Fiche de portage — Lot E : dettes de parité anciennes (recherche acteur, recherche multi-mots, réordre des favoris Direct)

> Auteur : `red1140-ios-porteur`, 2026-12-10. **Brief pour le dev iOS : aucun code écrit ici.**
> Source Android (LECTURE SEULE) : `mytv-player/` — `data/local/db/{Entities,Daos}.kt`,
> `data/repository/{CatalogRepository,CastIndexRepository,PlaylistUserDataRepository,XtreamRepository}.kt`,
> `di/DatabaseModule.kt`, `ui/search/SearchViewModel.kt`, `ui/live/{LiveViewModel,LiveScreen,LiveEpgGrid}.kt`,
> `CLAUDE.md` (entrées v1.08, v1.09, v1.11, « Recherche », « Base de données »), `strings.xml`
> (`changelog_v1_08/09/11`, `live_move_up/down`, `search_*`), + `git log` Android.
> Source iOS (relue le 2026-12-10) : `Storage/{AppDatabase,CatalogStore,CatalogRecords}.swift`,
> `UI/{SearchView,LiveView,FavoritesView,MoviesView,SeriesDetailView}.swift`,
> `Networking/{XtreamDTOs,XtreamMapping,XtreamRepository}.swift`, `Model/DomainModels.swift`,
> `Tests/PeachTVPlusTests/CatalogStoreTests.swift`, `docs/{PORT-SPEC,ANDROID-DELTAS}.md`.
> Tout est « à valider par la CI » puis « recette appareil » : rien n'a été compilé ici.

## 0. Résumé et DÉCOUVERTES (à lire en premier)

| # | Écart | État iOS réel | Taille | Risque |
|---|---|---|---|---|
| E1 | Recherche par acteur | Table `cast_index` + `CastIndexRecord` **créées mais jamais écrites ni lues** ; `MovieDetail.cast`/`SeriesDetail.cast` sont décodés puis **jamais affichés ni indexés** | M | moyen (nouvelle migration + table FTS5) |
| E2 | Recherche multi-mots | **Déjà ET-logique** (`FTS5Pattern(matchingAllTokensIn:)`) mais mots **entiers seulement** : « sta » ne trouve pas « Star » ; aucune garde de longueur | S | faible |
| E3 | Réordre manuel des favoris Direct | Rien : pas de colonne d'ordre ; « Favoris » du Direct trié **par nom**, `FavoritesView` trié `addedAt DESC` | M | moyen (migration + `LiveView`/`CatalogStore` fichiers partagés) |

### DÉCOUVERTE 1 — la recherche par acteur Android est DÉJÀ MORTE à HEAD (le registre et le CLAUDE.md mentent)

Vérifié par `git log -S` / `git show` dans `mytv-player` :

- La recherche par acteur a existé (commit `fcf7a57`, 2026-11-03) : `MovieDao.search` / `SeriesDao.search`
  faisaient `WHERE name LIKE '%q%' OR streamId IN (SELECT itemId FROM cast_index WHERE contentType='vod' AND castNames LIKE '%q%')`.
- **Le commit `5cc19fa` (2026-11-04, « XfluX ») l'a RETIRÉE** : message « Recherche par titre uniquement
  (retrait de la recherche par acteur) ». Les DAO ne contiennent plus aucune jointure `cast_index`.
- La v1.09 (`strings.xml` `changelog_v1_09` : « films, séries, chaînes et acteurs ») et le `CLAUDE.md` Android
  (« Portée (v1.09) … plus l'acteur ») **décrivent une fonction qui n'est plus dans le code**.
- Aujourd'hui sur Android : `CatalogRepository.movieDetail/seriesDetail` **écrivent** encore `cast_index`
  (`castIndex.indexMovie/indexSeries`), `clearAll()` le vide au changement de source, mais **rien ne le lit**
  (`multiWordSearch` v1.11 ne regarde que `name`). Index en écriture seule. Le seul vestige UI est un commentaire
  dans `SearchViewModel.init`.
- Hint de recherche Android = « Rechercher par titre » (aucune mention d'acteur).

Conséquence : **il n'y a pas de comportement Android de référence « tel que livré »** pour l'acteur. Cette fiche
décrit le comportement **documenté/voulu** (changelog v1.09 + requête d'origine `fcf7a57`/`075c3fa`), pas ce que
fait l'APK 1.24. À signaler à l'utilisateur : c'est soit une **régression Android à corriger** (ré-ajouter la
jointure dans `CatalogRepository.multiWordSearch`, hors périmètre ici : Android est en lecture seule), soit un
choix assumé qu'il faut alors retirer du changelog. **Décision à lui demander avant de lancer E1 (voir §6, Q1).**
Le registre `features.json` (`search-actor`, `android: done`) devrait passer à `partial` avec cette note (lot F).

### DÉCOUVERTE 2 — E2 est à moitié fait côté iOS

`CatalogStore.search*` utilise déjà `FTS5Pattern(matchingAllTokensIn:)` : « star wars » → `"star" "wars"` (ET, ordre
indifférent). Le registre disait `missing` : faux, c'est `partial`. Il manque la sémantique **sous-chaîne** d'Android
(voir E2) et les garde-fous.

### DÉCOUVERTE 3 — la fiche iOS n'affiche pas la distribution

Android affiche « Distribution » (`detail_cast`) sur les fiches film/série (`MovieDetailScreen.kt:129`). iOS décode
`cast` mais `MoviesView`/`SeriesDetailView` ne l'affichent pas. Petit écart d'affichage, naturellement groupé avec E1
(l'utilisateur doit voir les noms qu'il peut chercher).

---

## E1 — Recherche par ACTEUR (index paresseux)

### E1.1 Comportement cible (voulu Android v1.09, adapté iOS)

1. **Peuplement paresseux, jamais de fond.** Quand l'utilisateur **ouvre une fiche** film (`get_vod_info`) ou série
   (`get_series_info`), si `info.cast` est non vide, on enregistre `cast_index[type:id] = cast` (chaîne brute
   « Acteur 1, Acteur 2, … »). **Aucun indexeur de fond** (risque de bannissement du serveur Xtream : un appel
   `get_vod_info` par titre sur 50 000 films est interdit). Meilleur effort : échec réseau = pas d'indexation, pas d'erreur
   visible.
2. **Requête.** Dans Recherche, la saisie est testée **séparément** contre les titres (FTS existante) **et** contre
   l'index des acteurs. Un film/une série apparaît s'il y a **match titre OU match acteur**. Les chaînes Direct restent
   titre seulement (pas de distribution).
   - Sémantique multi-mots appliquée **champ par champ** : tous les mots dans le titre, **ou** tous les mots dans
     la distribution (« tom hanks » trouve « Tom Hanks, Meg Ryan »). **Pas** de mélange inter-champs
     (« hanks forrest » ne combine pas un mot d'acteur et un mot de titre) — Android ne l'a jamais fait ; hypothèse H3.
3. **UI de résultats : inchangée.** Mêmes sections « Direct / Films / Séries » ; un résultat trouvé par acteur est
   affiché comme n'importe quel autre (comme Android : aucune étiquette « trouvé via acteur »). Tri par nom, une seule
   rangée par titre (dédoublonnage : un titre trouvé par titre ET par acteur n'apparaît qu'une fois — `OR`/`IN`, pas `UNION ALL`).
4. **Cycle de vie de l'index.** Vidé à **chaque changement de source active** (`CatalogStore.clearCatalog()` le fait
   déjà) et à l'effacement total (`clearAll()` le fait déjà — loi 25). Il n'est **pas** scopé par `playlistId` (comme
   Android) parce qu'il est vidé à la bascule. Il **survit** à un simple rafraîchissement du catalogue (table séparée
   de `movies`/`series`, qui sont réécrites par `replace`).
5. **État vide honnête (déviation iOS assumée D-E1a).** L'index n'est rempli qu'au fil des fiches ouvertes : un
   utilisateur qui tape « Tom Hanks » sur une install neuve n'obtient rien. Android ne l'explique pas ; iOS ajoute
   **une ligne d'aide** dans l'état « Rechercher » (écran vide) : « Chaînes, films et séries par titre. Les acteurs
   sont reconnus pour les fiches que vous avez déjà ouvertes. » (via `String(localized:)`). Placeholder du champ :
   « Titre ou acteur » (au lieu de « Titre »).
6. **Affichage de la distribution sur la fiche** (écart d'affichage 3) : ligne « Distribution : A, B, C » sous
   genre/date dans `MoviesView` (fiche film) et `SeriesDetailView`, masquée si vide. Texte serveur = **donnée
   hostile** : `Text(verbatim:)`, pas d'interprétation Markdown/URL.
7. **Cas limites** : titre sans `cast` (Xtream renvoie souvent `""`/absent) → rien indexé ; liste M3U → pas de
   fiche VOD, donc jamais d'index (aucune action) ; hors-ligne → l'ouverture d'une fiche échoue déjà silencieusement.

### E1.2 Équivalences Kotlin → Swift

| Android | iOS |
|---|---|
| `CastIndexEntity(contentType,itemId,castNames)` PK composite | `CastIndexRecord(itemKey,castNames)` **existe déjà** (`Storage/CatalogRecords.swift:107`), PK texte `itemKey`. **Convention à fixer** : `itemKey = "\(ContentType.rawValue):\(id)"` → `"vod:123"`, `"series:456"` (hypothèse H2 : aucun code n'écrit encore la table, donc la convention est libre) |
| `CastIndexRepository.indexMovie/indexSeries` | nouvelle méthode `CatalogStore.indexCast(type:itemId:castNames:)` (upsert, **ignore blanc**) — `Storage/CatalogStore.swift` |
| appel dans `CatalogRepository.movieDetail/seriesDetail` | appel depuis `XtreamRepository.movieDetail(for:)` / `seriesDetail(for:)` (`Networking/XtreamRepository.swift:295-305`) ou, plus propre, depuis les ViewModels de fiche (`MovieDetailViewModel.load`, `SeriesDetailViewModel.load`) via `container.catalogStore` |
| `cast_index` LIKE | **FTS5** `cast_index_ft` (nouvelle table virtuelle synchronisée, migration additive — voir E1.3) |
| `SearchViewModel.resultFlow` + `multiWordSearch` | `SearchViewModel.search()` (`UI/SearchView.swift:22`) appelle `searchMovies`/`searchSeries` **étendus** |

**Fichiers iOS à toucher** : `Storage/AppDatabase.swift` (migration), `Storage/CatalogStore.swift` (index + requêtes),
`Storage/CatalogRecords.swift` (rien si `itemKey` garde sa forme), `UI/SearchView.swift` (placeholder + texte d'aide),
`UI/MoviesView.swift` + `UI/SeriesDetailView.swift` (indexation + affichage Distribution),
`Tests/PeachTVPlusTests/CatalogStoreTests.swift`. **Fichiers partagés « à risque » (R4)** : `CatalogStore`,
`SearchView` ; `HomeView`/`AppContainer`/`project.yml` **non touchés**.

### E1.3 Données et requêtes

- **Migration additive** `migrator.registerMigration("v4-cast-fts") { … }` (à renommer selon l'ordre réel de fusion avec E3,
  voir §5) :
  `db.create(virtualTable: "cast_index_ft", using: FTS5()) { t in t.synchronize(withTable: "cast_index"); t.column("castNames") }`
  — même mécanisme que `movies_ft` (v1). **Jamais** de drop/recreate de `cast_index`. La table de contenu a une PK texte
  mais est une table à `rowid` ordinaire (pas `WITHOUT ROWID`) → `synchronize` fonctionne (le `INSERT OR REPLACE` génère
  delete+insert, couverts par les triggers). Table vide aujourd'hui (jamais écrite) → pas de reconstruction coûteuse.
- **Requête films** (idem séries avec `series`/`series_ft` et préfixe `series:`), mots liés en **paramètres**, jamais
  concaténés :
  ```
  SELECT movies.* FROM movies
  WHERE movies.rowid IN (SELECT rowid FROM movies_ft WHERE movies_ft MATCH :pattern)
     OR 'vod:' || movies.streamId IN (
          SELECT cast_index.itemKey FROM cast_index
          JOIN cast_index_ft ON cast_index_ft.rowid = cast_index.rowid
          WHERE cast_index_ft MATCH :pattern AND cast_index.itemKey LIKE 'vod:%')
  ORDER BY movies.name LIMIT :limit OFFSET :offset
  ```
  Piège connu (`pieges-runtime-swiftui.md`) : **toujours** joindre/interroger la table `*_ft`, jamais `MATCH` sur
  la table de contenu (renvoie vide, erreur avalée par `try?`). Le `rowid IN (subselect)` évite le piège.
- Pattern : un seul `FTS5Pattern` construit une fois (voir E2) réutilisé pour titre et acteur.
- Index SQL supplémentaire : aucun (table petite, PK suffisante).
- Stocker `castNames` tel que reçu (borné : tronquer à ~2000 caractères avant insertion — défensif, la distribution
  Xtream est parfois énorme). Pas de journalisation du contenu (vie privée : pas de PII, mais règle générale
  « rien de serveur dans les logs »).

### E1.4 Pièges connus

- **Android** : `cast` est un mot réservé SQLite → colonne **`castNames`** (déjà respecté côté iOS ; ne jamais
  renommer). La recherche acteur a été **retirée par erreur ou à dessein** sans mise à jour de la doc → ne pas
  « porter la doc », porter le comportement décrit en E1.1 et le **tester** (la régression Android est la preuve
  qu'un test manquait).
- **Anti-données-fantômes** : l'indexation se fait *après* un `await` réseau. Si la liste active change pendant
  l'appel, l'écriture polluerait le cache de l'autre liste. Capturer `container.repository.playlistEpoch` **avant**
  l'appel et n'indexer que si inchangé (même règle que `CatalogSyncService`, `PORT-SPEC §3`). Android n'a pas cette
  garde : défaut à ne pas reproduire.
- **Parsing défensif** : `info.cast` peut être absent, `null`, `""`, ou (rare) un non-String → `VodInfoDTO.cast` est
  déjà `String?` ; ne pas le changer en `FlexibleString` sans test. Aucune force-unwrap.
- **Isolation par liste** : l'index n'est pas scopé `playlistId`. Il **doit** être vidé à la bascule (déjà en place
  dans `clearCatalog()` ; ajouter un test pour le garantir contre une future régression).
- **Pas de littéral en dur** : tout texte neuf en FR via `String(localized:)` (ou clé `Text("…")` du catalogue).
- **FTS5 + migration** : une migration qui échoue au lancement = crash sur appareil avec données. **Test CI
  obligatoire** : ouvrir une base à l'étape `v2-downloads`, y mettre des favoris/positions, migrer jusqu'au bout,
  vérifier que rien n'est perdu (voir §E3.6, même test).

### E1.5 Déviations iOS assumées (E1)

- **D-E1a** : placeholder « Titre ou acteur » + ligne d'aide sur l'index paresseux (Android n'explique rien).
- **D-E1b** : FTS5 (`cast_index_ft`) plutôt que `LIKE` — insensible aux accents/à la casse (« penelope » trouve
  « Penélope ») et même moteur que la recherche par titre ; Android (`LIKE`) est sensible aux accents. Repli documenté si
  `synchronize` pose problème : `LIKE '%'||?||'%' ESCAPE '\'` par mot en `AND` (jokers `% _ \` échappés), table petite donc
  sans souci de perf.
- **D-E1c** : ajout de la ligne Distribution sur la fiche (déjà présente côté Android).

---

## E2 — Recherche MULTI-MOTS (Android v1.11)

### E2.1 Comportement Android (référence fiable, code lu)

`CatalogRepository.multiWordSearch(table, raw)` :
- `raw.trim().split(\s+)`, mots vides ignorés ; **aucun mot → 0 résultat** (`LIMIT 0`).
- Un `name LIKE '%' || ? || '%' ESCAPE '\'` **par mot**, reliés par **`AND`** → **ET logique, ordre indifférent,
  chaque mot est une SOUS-CHAÎNE** du titre (« tar » trouve « Star Trek » ; « trek star » aussi).
- Jokers `%` `_` `\` échappés (`escapeLike`) → cherchés littéralement ; mots **liés en paramètres** (pas d'injection).
- `ORDER BY name LIMIT 200`. Appliqué aux 3 tables : chaînes, films, séries.
- Garde-fous amont (`SearchViewModel`) : requête `trim().take(100)` ; **< 2 caractères → aucun résultat** (`MIN_QUERY`,
  texte « Tapez au moins 2 lettres… ») ; `.catch → liste vide`.
- Insensible à la casse (LIKE ASCII), **sensible aux accents** (limite Android).

### E2.2 État iOS et écart

Déjà : ET logique, ordre indifférent, insensible casse **et accents** (`unicode61`, plus fort qu'Android),
garde `q.count >= 2` dans `SearchViewModel.search()`, requêtes paramétrées, pattern vide → `[]`.

Écarts réels :
1. **Mots entiers seulement.** `FTS5Pattern(matchingAllTokensIn:)` produit `"star" "wars"` : il faut taper le mot
   complet. Or la recherche est « à chaque frappe » (`.onChange(of: vm.query)`) : tant que le dernier mot n'est pas
   fini, **aucun résultat** (« star wa » → rien). Android affiche des résultats dès la 2ᵉ lettre.
2. **Pas de borne de longueur** (Android : 100 car.). Un très long collage construit un énorme `MATCH`.
3. **Limites de résultats** : iOS `LIMIT 50` (défaut `CatalogStore.search*`) vs Android `LIMIT 200`.
4. **Aucun test** du cas multi-mots (le test existant ne couvre qu'un mot).

### E2.3 Comportement cible

- Chaque mot de la saisie est **un préfixe de mot** du titre : « trek star » → « Star Trek » ; « sta wa » → « Star Wars ».
  ET logique, ordre indifférent.
- Saisie bornée à 100 caractères (`String(q.prefix(100))`) avant construction du pattern.
- Résultats : `LIMIT 200` par section (aligner sur Android ; les sections étant des `List`, c'est supportable — à confirmer en
  recette sur gros catalogue, sinon rester à 100).

### E2.4 Changement technique

- `Storage/CatalogStore.swift` : remplacer `FTS5Pattern(matchingAllTokensIn:)` par
  **`FTS5Pattern(matchingAllPrefixesIn:)`** dans `searchLiveChannels/searchMovies/searchSeries`. **Factoriser** la
  construction du pattern dans une petite fonction privée (`searchPattern(_ raw: String) -> FTS5Pattern?`) qui :
  trim + `prefix(100)` + retourne `nil` si vide ; elle sera **réutilisée par E1** (même pattern pour titre et acteur).
  GRDB ≥ 4 fournit `matchingAllPrefixesIn:` (le projet est en `from: "6.0.0"`) — API existante, aucun SQL à écrire à la
  main, donc **aucun risque d'injection de syntaxe FTS5** (les guillemets/`-`/`*`/`:` saisis sont neutralisés par l'API).
  Une saisie faite uniquement de ponctuation → `nil` → `[]` (à tester : `"***"`, `"\""`, `"-"`).
- `UI/SearchView.swift` : `search()` reste synchrone (instantané sur FTS) ; garder `guard q.count >= 2`. Ajouter l'état
  « Tapez au moins 2 lettres » **seulement si** on veut la parité exacte du texte Android — déjà couvert par l'écran
  « Rechercher » (état court) : **pas de changement requis**.
- `limit:` par défaut 50 → 200 (`CatalogStore.search*`), ou paramètre passé par `SearchViewModel`.

### E2.5 Déviation iOS assumée (E2)

- **D-E2a : préfixe de mot, pas sous-chaîne.** Android trouve « tar » dans « S**tar** Trek » (LIKE `%tar%`). FTS5 préfixe
  ne trouve que « tar » au **début** d'un mot. Raison : FTS5 sur 10 k–50 k titres est indexé (jamais de balayage complet —
  règle du projet), le LIKE infixe obligerait à scanner toutes les lignes à chaque frappe. Alternative écartée :
  tokenizer `trigram` (vraie sous-chaîne, mais ≥ 3 caractères, exige **de nouvelles tables FTS** + reconstruction
  de ~100 k lignes sur appareil, risque et poids disproportionnés pour un usage marginal). Si la recette juge le préfixe
  insuffisant, la trigram reste une piste ultérieure (nouvelle migration additive, anciennes tables conservées).
- **D-E2b : insensible aux accents** (mieux qu'Android) — conservé, à documenter dans `ANDROID-DELTAS.md`.

### E2.6 Pièges
- `try?` avale les erreurs FTS : le test doit **vérifier le nombre de résultats**, pas seulement l'absence de crash.
- Ne **pas** ajouter de filtre mémoire « en plus » pour rattraper les sous-chaînes (interdit : catalogues énormes).
- Ne pas indexer FTS sur `LiveChannelRecord.name` avec une autre colonne (la table `live_channels_ft` n'a que `name`).

---

## E3 — RÉORDRE MANUEL des favoris Direct (Android v1.08)

### E3.1 Comportement Android (référence fiable)

- **Où** : dans la catégorie synthétique **« Favoris »** du Direct (`FAVORITES_CATEGORY_ID = "__fav__"`, en tête de la
  liste de catégories, sélectionnée par défaut s'il existe des favoris). **Uniquement** là : `reorderable = (selected == FAVORITES)`.
- **Geste** : appui long sur une chaîne → menu contextuel avec en plus **Monter** / **Descendre**
  (`live_move_up/down`), **désactivés** en tête / en queue. **Pas de glisser-déposer** — choix assumé : la grille Direct a
  un défilement horizontal par ligne, un drag entrerait en conflit.
- **Persistance** : colonne `favorites.sortOrder INTEGER NOT NULL DEFAULT 0` (migration Room v8→v9 additive). Clé
  primaire des favoris = (`playlistId`, `contentType`, `itemId`) → l'ordre est **scopé par liste**. Tri partout :
  `ORDER BY sortOrder ASC, addedAt DESC`. `0` = jamais placé → « plus récent d'abord ».
- **Réécriture dense** : `FavoriteDao.reorder` écrit 1..n pour la liste complète affichée, **en une transaction**
  (`LiveViewModel.moveFavorite` → `XtreamRepository.reorderLiveFavorites` → `PlaylistUserDataRepository` → `FavoriteDao.reorder`).
- **Règle de (ré)ajout** : un favori ajouté (ou ré-ajouté) a `sortOrder = 0` → il apparaît **en tête** (au-dessus des
  placés 1..n, entre « non placés » par `addedAt` décroissant) jusqu'à ce qu'on le place.
- **Catégorie « Favoris »** : `favoriteChannels()` suit l'ordre de la table `favorites` (`map` sur `favs`, pas tri par nom)
  et **reconstruit une chaîne minimale** pour un favori absent du cache catalogue.
- Android : `FavoritesScreen` (onglet) utilise le même DAO donc respecte aussi l'ordre, **sans** geste de réordre dedans.
- Réorganisation **sans effet** sur les films/séries (leur `sortOrder` reste 0 → tri `addedAt DESC` inchangé).
- Limite connue Android (à ne pas reproduire) : `moveFavorite` calcule depuis la liste **affichée**
  (chaînes masquées exclues) → les favoris masqués ne reçoivent pas de rang → doublons de rang possibles avec
  une séquence « dense » incomplète. Voir E3.3.

### E3.2 Comportement cible iOS

1. **Direct → catégorie « ★ Favoris »** (`LiveView`) : l'ordre affiché = ordre manuel (puis `addedAt DESC`) au lieu
   du tri alphabétique actuel.
2. **Appui long (menu contextuel existant, `LiveView.channelCell`)** : dans « ★ Favoris » seulement, ajouter
   **« Monter »** et **« Descendre »** (icônes `arrow.up` / `arrow.down`), `disabled` en tête / en queue (parité
   Android, **requise**). Aucun changement dans les autres catégories. Même comportement iPhone et iPad (la grille
   horizontale + le même conflit de geste valent sur iOS : `.onMove` est **inutilisable** dans ce `ScrollView`+`LazyVStack`,
   il exige une `List`).
3. **Onglet Favoris → section « Direct »** (`FavoritesView`, une vraie `List`) : l'ordre affiché = ordre manuel
   (même tri). **Bonus iOS (déviation D-E3a, optionnel, S)** : `.onMove` sur le `ForEach` de la section Direct, avec un
   bouton `EditButton` en barre de navigation (visible seulement s'il y a ≥ 2 favoris Direct). Persiste par la même API.
   Films/séries : **pas** de réordre.
4. **Retour visuel** : après « Monter/Descendre », la ligne reste visible/à sa nouvelle place (la grille se recharge ;
   scroller vers la chaîne déplacée n'est pas exigé — Android ne le fait pas).
5. **Règle de (ré)ajout** : ajouter une chaîne aux favoris → en tête (sortOrder 0). Retirer un favori ne
   renumérote pas (les trous sont inoffensifs).
6. **États** : zéro favori → pas de catégorie « Favoris » (déjà le cas) ; un seul → Monter/Descendre désactivés ;
   chaîne favorite introuvable dans le cache (catalogue pas encore chargé) → hypothèse H4 : afficher une chaîne minimale
   reconstruite du favori (`name`, `posterURL`→`iconURL`) comme Android. **Aujourd'hui iOS la perd silencieusement**
   (`liveChannels(ids:)` ne renvoie que le cache) — correctif de parité inclus dans E3 car il est sur le même chemin de code
   (voir E3.4). Marqué « à discuter » si le dev juge que ça dépasse le lot.

### E3.3 Données

- **Migration GRDB additive** `migrator.registerMigration("v3-favorites-sortorder") { db in try db.alter(table: "favorites") { t in t.add(column: "sortOrder", .integer).notNull().defaults(to: 0) } }`
  — `Storage/AppDatabase.swift`, **après** `v2-downloads`. Équivalent exact de `MIGRATION_8_9`
  (`ADD COLUMN … NOT NULL DEFAULT 0`). Les lignes existantes prennent 0 → ordre actuel conservé (`addedAt DESC`).
  **Jamais** de drop/recréation de `favorites` (perte des favoris = faute grave).
- `Storage/CatalogRecords.swift` : `FavoriteRecord` gagne `var sortOrder: Int = 0` (valeur par défaut pour garder compilables
  l'unique site d'init — `CatalogStore.addFavorite` ligne 173 — et les tests).
  ⚠ `addFavorite` utilise `insert(onConflict: .replace)` : une ré-insertion remet `sortOrder` à 0, ce qui **est** la règle
  voulue (ré-ajout en tête) ; ne pas « préserver l'ancien rang ».
- `Storage/CatalogStore.swift` :
  - `favorites(playlistId:contentType:)` : `.order(Column("sortOrder").asc, Column("addedAt").desc)` (tous types : vod/series
    restent à 0, donc inchangés).
  - **Nouvelle** `reorderFavorites(playlistId:contentType:orderedItemIds:) throws` : **une seule** `writer.write` ; pour
    chaque id, `UPDATE favorites SET sortOrder = ? WHERE playlistId = ? AND contentType = ? AND itemId = ?` avec rang
    `index + 1`. **Toujours scopé `playlistId` + `contentType`.**
  - **Règle anti-trou/doublon (corrige la limite Android)** : le VM calcule la nouvelle séquence sur **tous** les favoris Direct
    de la liste active (visibles **et** masqués), pas seulement les chaînes affichées ; un déplacement échange la chaîne
    avec son **voisin visible** dans cette séquence complète.
  - `purgePlaylist` / `clearAll` : inchangés (suppriment les lignes entières).
- **Pas de nouvel index** (volumétrie favoris minuscule).

### E3.4 Équivalences Kotlin → Swift et fichiers

| Android | iOS |
|---|---|
| `FavoriteEntity.sortOrder` + `MIGRATION_8_9` | `FavoriteRecord.sortOrder` + migration `v3-favorites-sortorder` (`AppDatabase.swift`, `CatalogRecords.swift`) |
| `FavoriteDao.observe … ORDER BY sortOrder ASC, addedAt DESC` | `CatalogStore.favorites(...)` ordre composé |
| `FavoriteDao.reorder` (`@Transaction`) | `CatalogStore.reorderFavorites(...)` (une `write`) |
| `LiveViewModel.favoriteChannels()` (ordre = ordre des favoris) | `LiveViewModel.reloadChannels()` branche `favoritesCategoryId` : **remplacer** `.sorted { name }` par un mapping **dans l'ordre des favoris** (`favoriteIds: Set<String>` perd l'ordre → ajouter `@Published private(set) var favoriteOrder: [String]` alimenté par `loadFavHidden()`) ; reconstruire une `LiveChannel` minimale pour les ids absents du cache (H4) |
| `LiveViewModel.moveFavorite(from,to)` | `LiveViewModel.moveFavorite(_ c: LiveChannel, up: Bool)` (+ `canMoveUp/Down(_:)` pour désactiver les entrées de menu) |
| `DropdownMenuItem` « Monter/Descendre » (`LiveEpgGrid`) | deux `Button` dans le `.contextMenu` de `LiveView.channelCell`, `.disabled(!vm.canMoveUp(channel))`, affichés si `vm.selectedCategoryId == LiveViewModel.favoritesCategoryId` ; libellés `String(localized: "Monter")` / `"Descendre"` |
| (aucun) | bonus : `.onMove` + `EditButton` dans `FavoritesView` section Direct → `FavoritesViewModel.moveLive(from: IndexSet, to: Int)` → `reorderFavorites` ; `vm.reload()` ensuite |

**Fichiers iOS touchés** : `Storage/AppDatabase.swift`, `Storage/CatalogRecords.swift`, `Storage/CatalogStore.swift`,
`UI/LiveView.swift`, `UI/FavoritesView.swift`, `Tests/PeachTVPlusTests/CatalogStoreTests.swift`.
**Fichiers partagés « à risque » (R4)** : `CatalogStore`, `AppDatabase` (migrateur — **un seul écrivain**, voir §5).
`HomeView`/`AppContainer`/`project.yml`/`SearchView` **non touchés** par E3.

### E3.5 Pièges

- **Android** : ne pas reproduire le rang « dense sur la liste affichée seulement » (E3.3) ; ne pas supposer que la
  position de `channels[idx]` du VM est l'index d'une séquence persistée.
- **iOS probables** : `.onMove` dans un `ScrollView`/`LazyVStack` = **sans effet** (il faut `List`) — d'où le menu ;
  `ForEach(..., id: \.itemId)` obligatoire pour `.onMove` (déjà le cas dans `FavoritesView`) ; en mode édition
  les `swipeActions`/`Button` de ligne se comportent différemment → vérifier à l'appareil ;
  `contextMenu` recalculé à chaque `body` → le `disabled` doit venir d'un état publié (pas d'un calcul de `firstIndex`
  coûteux sur 1000 chaînes : utiliser `favoriteOrder`).
- **Isolation `playlistId`** : toute requête de réordre filtre `playlistId` **et** `contentType` ; un test avec deux listes
  est obligatoire (sinon on réordonne les favoris d'une autre liste).
- **Migration** : n'oublier ni de la déclarer dans `migrator` ni de garder l'ID stable ; ne jamais modifier `v1-catalogue`.
- **Texte** : « Monter »/« Descendre » via `String(localized:)`.

### E3.6 Déviations iOS assumées (E3)

- **D-E3a** : en plus du menu Monter/Descendre (parité), `.onMove` dans l'onglet Favoris (idiome Apple, absent d'Android).
  Optionnel : le dev peut le livrer en E3b ou le reporter sans bloquer la parité.
- **D-E3b** : rang calculé sur **tous** les favoris Direct de la liste (masqués inclus), au lieu de la seule liste affichée.
- **D-E3c** (H4) : favoris absents du cache = chaîne minimale reconstruite (parité Android) — **corrige un manque iOS**
  existant (non demandé explicitement).

---

## 5. Découpage proposé, propriété et ordre

Ordre conseillé : **E3 → E2 → E1** (valeur utilisateur par taille, et E2 prépare le helper de pattern que E1 réutilise).
E1 est **bloqué par la décision Q1** (§6). E2 et E3 peuvent partir sans attendre.

| Lot | Contenu | Écrivain | Fichiers partagés R4 | Migration |
|---|---|---|---|---|
| **E3** (M) | colonne `sortOrder`, tri, `reorderFavorites`, Monter/Descendre dans « ★ Favoris », ordre dans `FavoritesView`, correctif H4 ; **E3b optionnel** : `.onMove` + `EditButton` | `red1140-ios-dev` (stockage + SwiftUI) | `CatalogStore`, `AppDatabase` | `v3-favorites-sortorder` (additive) |
| **E2** (S) | `matchingAllPrefixesIn`, helper `searchPattern` (trim, 100 car., nil si vide), limite 200, tests | `red1140-ios-dev` | `CatalogStore` | aucune |
| **E1** (M) | indexation à l'ouverture des fiches (+ garde `playlistEpoch`), ligne « Distribution » sur fiches, `cast_index_ft`, requêtes titre-OU-acteur, placeholder + ligne d'aide, tests | `red1140-ios-dev` | `CatalogStore`, `AppDatabase`, `SearchView` | `v4-cast-fts` (additive) |

- **Un seul écrivain à la fois sur `AppDatabase.swift` et `CatalogStore.swift`** : E3 et E1 touchent tous deux le migrateur →
  **séquentiels, pas en parallèle** (sinon conflit d'ordre des migrations). Les identifiants `v3…`/`v4…` sont
  provisoires : prendre le prochain numéro libre au moment de la fusion, mais **l'ordre d'enregistrement ne doit jamais changer**
  une fois livré.
- Pas besoin de `red1140-ios-media`. **Audit sécurité** (`red1140-ios-security`) : léger, pour E1 uniquement
  (donnée serveur affichée = `verbatim`, cap de longueur stockée, pattern FTS jamais construit à la main, index vidé loi 25).
- **Préflight CI Doctor** : à passer par lot (nouvelle migration + virtual table = zone à risque de log rouge).

### « Terminé » et testabilité

| Lot | Terminé quand… | **CI simulateur (XCTest, base mémoire)** | **Recette appareil** |
|---|---|---|---|
| E3 | favoris existants gardent l'ordre après migration ; Monter/Descendre persistent ; « ★ Favoris » suit l'ordre manuel ; ré-ajout en tête | migration `v2→v3` sans perte (base à `v2-downloads` avec favoris + positions + téléchargements, `migrate(queue, upTo:)` puis complet) ; tri `sortOrder ASC, addedAt DESC` ; `reorderFavorites` en transaction ; **isolation 2 playlistId** ; vod/series non affectés ; `clearCatalog` garde l'ordre ; `purgePlaylist` ; ré-ajout → 0 ; rang incluant favoris masqués | menu contextuel (long press) sur iPhone/iPad, disabled en bornes, persistance après relance, ré-ajout, onglet Favoris cohérent, `.onMove` si livré |
| E2 | « trek star », « sta wa », accents, casse, ponctuation seule, >100 car., espaces multiples | `searchMovies("trek star")` / `"sta wa"` / `"étoile"` ↔ « Etoile » ; `"***"`, `"\""`, `"-"`, `""` → `[]` sans crash ; ordre des mots indifférent ; ≥ 200 résultats plafonnés ; test que `matchingAllTokensIn` (mot entier) **échouerait** sur « sta » (non-régression) | frappe réelle sur gros catalogue (latence, 50 k titres), clavier iPad |
| E1 | ouvrir une fiche indexe ; recherche par acteur trouve ; bascule de liste vide l'index ; migration sans perte | `indexCast` ignore blanc/tronque ; recherche « hanks » trouve film avec cast « Tom Hanks, … » ; titre+acteur sans doublon ; `clearCatalog`/`clearAll` vident `cast_index` (et `cast_index_ft` via triggers) ; migration `v3→v4` ; garde `playlistEpoch` (indexation abandonnée si epoch change) ; séries idem | vrai serveur Xtream : ouvrir une fiche puis chercher l'acteur ; fiche affiche « Distribution » ; ligne d'aide visible ; hors-ligne sans crash |

### Mises à jour de documentation à prévoir (pas faites ici)
- `docs/ANDROID-DELTAS.md` : consigner D-E1a/b/c, D-E2a/b, D-E3a/b/c et la découverte « acteur mort sur Android HEAD ».
- `CLAUDE.md` iOS (ligne « Recherche … acteur (index paresseux) ») : à nuancer tant que E1 n'est pas livré.
- Registre `/parite` (**lot F, pas maintenant**) : `search-actor` → android `partial` (ou `done` après correction Android), ios `missing` ;
  `search-multiword` → ios `partial` (mots entiers) puis `done` après E2 ; `fav-reorder` → ios `missing`.

## 6. Hypothèses et questions ouvertes

- **Q1 (bloquante pour E1) — l'utilisateur veut-il vraiment la recherche par acteur ?** Android HEAD ne la fait pas
  (Découverte 1). Options : (a) la livrer sur iOS d'après le comportement voulu **et** signaler à l'utilisateur qu'il doit
  la restaurer côté Android (parité réelle) ; (b) ne pas la livrer et corriger la doc/CLAUDE.md/changelog (parité sur « titre seulement »).
  Recommandation porteur : **(a)**, mais valider.
- **H1** : le comportement « voulu » = requête de `fcf7a57`/`075c3fa` (titre OU `castNames` sous-chaîne), étendue aux mots
  indépendants. L'état exact de v1.09 (jamais lancé avec acteur actif ?) est **introuvable** dans le code ; seul le
  changelog le dit.
- **H2** : convention `itemKey = "vod:ID"` / `"series:ID"` — non imposée (aucun code ne l'écrit encore ; `PORT-SPEC` ne la fixe pas).
- **H3** : multi-mots acteur = ET **dans** la distribution, pas de croisement titre/acteur.
- **H4** : reconstruire une chaîne minimale pour un favori hors cache dans « ★ Favoris » (parité Android) — manque iOS non demandé.
- **H5** : la limite 200 résultats est supportable dans une `List` SwiftUI — à confirmer en recette.
- **Non trouvé / non vérifié** : aucun test Android couvrant l'acteur ou le réordre (`app/src/test` non exploré en détail) ;
  la CI iOS n'exécute-t-elle pas déjà un test de migration ? (aucun test `migrate(upTo:)` trouvé dans `Tests/` — à créer).
- **Hors périmètre signalé** : la recherche d'émissions EPG (Android v1.06) a été retirée en v1.09 ; `ANDROID-DELTAS.md`
  §« v1.05–v1.07 » la liste encore comme « à ajouter » — **périmé, ne pas la porter**.
