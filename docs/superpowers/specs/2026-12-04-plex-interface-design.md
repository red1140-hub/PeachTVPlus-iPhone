# Conception — Interface Plex de PeachTV+ iOS

- **Date** : 2026-12-04
- **Statut** : **CONCEPTION COMPLÈTE — en attente de validation** (produit + architecture tranchés,
  builder-check faite, questions §7 toutes résolues). Étape suivante : **plan d'implémentation**
  (`writing-plans`) puis build DevRed1140-iOS. **Rien n'est codé avant validation du design par
  l'utilisateur** (gate brainstorming).
- **Portée** : application `PeachTV+_iPhone/` (iOS/iPadOS, Swift/SwiftUI, cible iOS 17+).
- **Référence de parité** : Android `../mytv-player` (lecture seule) + app Plex officielle pour
  les conventions de hubs.

---

## 1. Intention et pourquoi

PeachTV+ est aujourd'hui un lecteur **IPTV Xtream** (Direct / Films / Séries) + médiathèque
**locale** (onglet « Appareil »). L'utilisateur veut **ajouter une vraie seconde source de
contenu : son/ses serveur(s) Plex**, avec une interface qui ressemble à l'expérience Plex
qu'il connaît — et pas un simple listing à plat.

**Problème constaté** : il n'existe **aucun module Plex** dans l'app. Le protocole
`Media/MediaProvider.swift` l'anticipe (« local aujourd'hui, Plex demain ») mais aucun écran,
aucun point d'entrée, aucune icône ne permet d'y accéder. On conçoit donc l'interface Plex
**à neuf**.

**Pourquoi maintenant** : l'utilisateur consomme déjà son contenu via Plex ; il veut le
retrouver dans PeachTV+ avec les sections pré-calculées par le serveur (reprise, nouveautés,
recommandations) plutôt que de tout rebrowser.

---

## 2. Objectifs / Non-objectifs / Anti-objectifs

### Objectifs
1. **Point d'entrée visible** : Plex devient le **5ᵉ sous-onglet** de l'en-tête Accueil
   (`SectionTabs` de `HomeView`), à côté de Direct / Films / Séries / Appareil.
2. **Écran d'accueil Plex** à l'ouverture, peuplé des **hubs renvoyés par le serveur** (sections
   pré-définies par Plex), et non une liste brute.
3. **Choix du serveur et de la bibliothèque** via un **bouton « Bibliothèques/serveurs »** dans
   l'en-tête de l'accueil Plex.
4. Cohérence visuelle avec le reste de l'app : **mode sombre OLED forcé**, palette néon
   jaune→orange→rouge, **français exclusif**, adaptatif **iPhone + iPad**.
5. Réutiliser l'architecture existante : lecture via `VideoEngine` (AVPlayer/VLC), source via un
   futur `PlexProvider` conforme à `MediaProvider`.
6. **Téléchargement hors-ligne du contenu Plex** (films + épisodes) via le `DownloadManager`
   existant — même expérience que l'IPTV (onglet Téléchargements, bouton 6 états).

### Non-objectifs (hors de cette première version)
- Gestion multi-utilisateurs Plex / changement de profil / contrôle parental.
- Édition des métadonnées, gestion du serveur, transcodage forcé côté client.
- Synchronisation façon « Plex sync » côté serveur : on réutilise le **téléchargement maison**
  (`DownloadManager`), pas l'API de synchro serveur de Plex.
- **Tout sauf Films + Séries** : « Autres vidéos », TV Plex, musique, photos → **ignorés en v1**
  (tranché 2026-12-04).

### Anti-objectifs (ce qui ferait échouer la refonte même si ça « marche »)
- Un listing à plat qui ignore les hubs du serveur → l'utilisateur veut **l'expérience Plex**,
  pas un explorateur de fichiers.
- Dupliquer les écrans IPTV riches (grille EPG, saisons/épisodes) au lieu de réutiliser les
  patrons existants là où ils conviennent.
- Logger ou persister des identifiants / jetons Plex en clair (règles de sécurité CI).

---

## 3. Contraintes

- **Aucun Mac** : tout build/test se valide sur la **CI** (jamais « ça compile » → « à valider
  par la CI »). Pas de dépendance SPM Plex sans validation CI.
- **Protocole `MediaProvider`** déjà en place : la nouvelle source Plex doit s'y conformer ;
  l'UI ne doit pas connaître la provenance du média.
- **Sécurité** : jeton Plex au repos = **Keychain** (`...ThisDeviceOnly`) ; aucune URL/secret
  loguée (redaction) ; ATS / consentement HTTP par serveur comme pour Xtream ; contenu serveur
  (titres, images, hubs) = **données hostiles** (affichées, jamais interprétées).
- **Icônes** : l'utilisateur fournit les **assets** des 5 sous-onglets (`icon_<base>_on/off`,
  version colorée = actif, grise = inactif) — téléviseur rétro (Direct), clap (Films), pellicule
  (Séries), dossier (Appareil), **chevron (Plex)**. Ces assets **remplacent** les icônes
  actuelles des 4 onglets et **ajoutent** celle de Plex.

---

## 4. Décisions de conception actées (validées en maquette)

> Maquettes companion : `plex_home_accueil_iphone_v3_series` (accueil) — fond noir OLED,
> accent pêche/orangé.

1. **Entrée** : Plex = **5ᵉ sous-onglet** de `SectionTabs` (`HomeView`), libellé « Plex »,
   icône **chevron** (`icon_plex_on/off`). Ouvre `PlexHomeView` (nouveau).
2. **Renommage** : le 3ᵉ onglet reste **« Séries »** (et non « Télé »).
3. **En-tête de l'accueil Plex** : titre « Plex » à gauche, **bouton pilule
   « Bibliothèques »** (serveurs + bibliothèques) à droite.
4. **Rangées de l'accueil** = les **hubs du serveur**, défilement horizontal, dans l'ordre
   renvoyé par Plex. Exemples attendus :
   - **Continuer à regarder** (vignettes paysage + **barre de progression** pêche + temps restant),
   - **Récemment ajouté — Films** (affiches portrait),
   - **Meilleurs films non vus** (affiches portrait),
   - **+ toute autre section** selon les réglages du serveur (ne pas coder en dur la liste :
     afficher les hubs tels que le serveur les renvoie).
5. **Icônes** : adoption des assets fournis pour les 5 sous-onglets (voir §3).
6. **Connexion** (tranché 2026-12-04, précisé par la revue) : **saisie manuelle adresse serveur +
   jeton** (`X-Plex-Token`) comme voie principale, **+ login plex.tv optionnel** servant
   **uniquement à découvrir** les serveurs et leur statut (URI locales/distantes via **plex.direct**,
   en ligne/hors-ligne). Jetons stockés en **Keychain** (`...ThisDeviceOnly`). Aide « comment
   trouver mon jeton Plex » pour la voie manuelle.
7. **Multi-serveurs** (tranché 2026-12-04) : l'app gère **plusieurs serveurs** avec **bascule
   rapide** ; le **serveur actif** détermine les hubs et bibliothèques affichés. L'écran
   « Bibliothèques/serveurs » liste les serveurs (actif + **statut en ligne/hors-ligne**,
   **local vs distant**) → bibliothèques du serveur choisi, + action **« Ajouter un serveur »**.
8. **Fiches film/série** (tranché 2026-12-04) : affichent la **distribution avec acteurs
   cliquables** — toucher un acteur ouvre la **liste de ses titres** présents sur le serveur Plex
   (nouvel écran « Titres d'un acteur »).
9. **Parcourir une bibliothèque** (hypothèse de conception, à confirmer) : **réutilise la grille
   d'affiches existante** (style Films/Séries — 3 colonnes en portrait téléphone, plus en
   paysage/iPad, tris/filtres) plutôt qu'un écran neuf.
10. **Recherche** (tranché 2026-12-04) : **intégrée à l'onglet Recherche global** — une seule
    recherche couvre **IPTV + médiathèque locale + Plex** (serveur actif) ; résultats **regroupés
    par source**. Pas de barre de recherche propre au module Plex.
11. **Types de bibliothèque** (tranché 2026-12-04) : v1 expose **uniquement Films + Séries** ; les
    autres bibliothèques du serveur (Autres vidéos, TV Plex, musique, photos) sont **ignorées**.
12. **iPad** (tranché 2026-12-04) : vue **adaptée `NavigationSplitView`** — colonne latérale
    (serveurs + bibliothèques, et saisons pour une série), contenu/détail à droite ; cohérent avec
    le reste de l'app.
13. **Hors-ligne** (tranché 2026-12-04) : le **téléchargement hors-ligne s'étend au contenu Plex**
    (films + épisodes) dès la v1, via le `DownloadManager` existant ; les téléchargements Plex
    apparaissent dans l'onglet **Téléchargements** (sections Films/Séries), avec réinjection du
    jeton + garde-fou d'hôte comme pour l'IPTV.
14. **Progression en retour** (tranché 2026-12-04) : PeachTV+ **renvoie la progression** (reprise +
    vu/non-vu) au serveur Plex (`/:/timeline`, `X-Plex-Client-Identifier` stable) pour garder les
    hubs et les autres clients Plex cohérents ; la reprise locale `playback_positions` reste le
    cache rapide.

---

## 5. Écrans (le détail de la « refonte complète »)

> Seul l'**accueil Plex** est spécifié/maquetté. Les écrans ci-dessous sont **à concevoir** avec
> l'utilisateur avant toute implémentation (ils font partie de « l'interface complète de Plex »).

| Écran | Statut | Rôle |
|---|---|---|
| **Accueil Plex** (`PlexHomeView`) | ✅ maquetté | Hubs du serveur + bouton Bibliothèques |
| **Bibliothèques / serveurs** | 🟡 en conception | **Liste multi-serveurs** (actif + statut en ligne / local vs distant) → bibliothèques du serveur choisi ; **« Ajouter un serveur »** |
| **Parcourir une bibliothèque** | 🟡 réutilise l'existant | Grille d'affiches (style Films/Séries, 3 col. + filtres A–Z/genre/année/non vus) |
| **Fiche film** | 🟡 en conception | Affiche, synopsis, **distribution cliquable**, Lire/Reprendre, note/durée/année/genres |
| **Fiche série** | 🟡 en conception | Saisons → épisodes, reprise, vu/non vu, **distribution cliquable** |
| **Titres d'un acteur** | 🟡 en conception | Grille des films/séries de l'acteur présents sur le serveur (ouvert depuis une fiche) |
| **Connexion serveur** | 🟡 en conception | **Adresse serveur + jeton** (`X-Plex-Token`) saisis à la main, stockés en Keychain ; aide pour trouver le jeton |
| **Recherche** | 🟡 intègre l'existant | L'onglet Recherche global couvre aussi Plex (serveur actif) ; résultats regroupés par source |
| **Lecture** | 🟡 réutilise l'existant | Réutilise `VideoEngine`/lecteur plein écran existant ; reprise de position Plex |
| **Téléchargement hors-ligne** | 🟡 en conception | Bouton télécharger sur fiches film/épisode → `DownloadManager` existant ; visible dans l'onglet Téléchargements |
| **États vides / erreurs** | 🟡 maquetté | Aucun serveur, hors-ligne, jeton expiré, bibliothèque vide — chacun avec son action |

---

## 6. Architecture pressentie (à confirmer par l'équipe dev)

- `PlexProvider: MediaProvider` (nouveau) — énumère les hubs/bibliothèques, résout l'URL de flux
  (HLS pour AirPlay/Cast, repli direct play).
- Couche réseau Plex séparée (API `plex.tv` + API serveur local) ; DTOs décodés **défensivement**
  (parsing tolérant, jamais de crash sur JSON inattendu) comme côté Xtream.
- Jeton/serveurs persistés en **Keychain** ; sélection du serveur actif = état applicatif.
- `PlexHomeView` consomme des **hubs génériques** (titre + type d'affichage + items) pour ne pas
  coder en dur la liste des sections.
- **Téléchargement** : `PlexProvider` fournit une **URL téléchargeable** (direct play) + le jeton ;
  le `DownloadManager` existant la prend en charge (réinjection jeton + garde-fou d'hôte,
  anti-downgrade HTTPS→HTTP, nom local anti path-traversal, dossier hors backup iCloud).

---

## 6bis. Précisions d'architecture — revue builder-check (2026-12-04)

Une relecture « ingénieur iOS » a confirmé que le produit (§7) est tranché, mais a relevé des choix
techniques que le constructeur doit connaître. **Tranchés ici** (appels de conception) :

- **Modèle de données** : `MediaProvider`/`MediaItem` (navigation à plat) **ne suffit pas** pour l'UI
  Plex (hubs, affiches, progression, vu/non-vu, séries→saisons→épisodes, distribution, filtres).
  → `PlexProvider` expose des **modèles Plex riches dédiés**. L'objectif §2.5 est **assoupli** : les
  écrans Plex riches sont **conscients de Plex** (comme les écrans IPTV le sont de Xtream) ; seule la
  **lecture** reste agnostique (une `URL` passée au `VideoEngine`).
- **Catalogue live, pas de miroir GRDB** : hubs/bibliothèques récupérés **en direct** du serveur
  actif. **Hors ligne = uniquement le contenu téléchargé** (pas le parcours complet d'une biblio).
  Pas de nouvelle table catalogue Plex (seules les métadonnées des téléchargements sont persistées).
- **Lecture v1 = direct play** via `VideoEngine` (AVPlayer + **VLC** pour MKV/HEVC/AC3 → dépend de
  **M3b**). Le **transcodage HLS** serveur (sessions, `X-Plex-Client-Identifier`) est **hors v1**.
- **Téléchargement** = l'**original direct-play** seulement. Jeton Plex = **query-param**
  (`X-Plex-Token=`) : URL **persistée sans jeton**, réinjecté à la volée (jamais de jeton en clair
  dans une URL stockée → règle sécurité CI ; adapter le masquage `__cred__` qui vise un chemin).
- **Recherche** = requête **live** `/hubs/search` (le contenu Plex n'est pas dans le FTS local),
  résultats regroupés par source. « Titres d'un acteur » = filtrage par **tag acteur propre à chaque
  bibliothèque** (`?actor=<tagID>`), agrégé sur Films + Séries du serveur.
- **iPad** : **pas** de `NavigationSplitView` imbriqués — Plex s'intègre au **split-view de niveau
  app** (serveurs/bibliothèques au niveau colonne/contenu, pas une 2ᵉ sidebar).
- **Parité** : Plex est une **fonction iOS-native neuve** (inexistante côté Android `mytv-player`) ;
  Android/web ne sont pas un prérequis (entrée `/parite` possible plus tard).

**Les deux points rouverts ont été tranchés (2026-12-04)** : **login plex.tv optionnel** pour la
découverte (§4.6) ; progression **renvoyée au serveur** (§4.14). Bonus : la découverte plex.tv
fournit des URI **plex.direct** à **certificat valide**, ce qui lève le souci de certificat non
concordant pour l'accès distant (l'accès local manuel reste en HTTP avec consentement, ou via le nom
plex.direct ; **jamais** de TrustAll).

---

## 7. Questions ouvertes (à trancher avec l'utilisateur)

1. ~~Appairage~~ — **TRANCHÉ (2026-12-04)** : **saisie manuelle adresse serveur + jeton**
   (`X-Plex-Token`), stocké en Keychain. Pas d'OAuth plex.tv.
2. ~~Multi-serveurs~~ — **TRANCHÉ (2026-12-04)** : **plusieurs serveurs** avec bascule rapide.
3. ~~Recherche~~ — **TRANCHÉ (2026-12-04)** : **intégrée à l'onglet Recherche global** (IPTV + local + Plex).
4. ~~Types de bibliothèque~~ — **TRANCHÉ (2026-12-04)** : **Films + Séries uniquement** (autres types ignorés en v1).
5. ~~iPad~~ — **TRANCHÉ (2026-12-04)** : **oui, `NavigationSplitView`** (serveurs/bibliothèques en colonne latérale).
6. ~~Hors-ligne~~ — **TRANCHÉ (2026-12-04)** : **oui, dès la v1** — téléchargement du contenu Plex via le `DownloadManager` existant.
7. ~~Découverte des serveurs sans plex.tv~~ — **TRANCHÉ (2026-12-04)** : **login plex.tv optionnel**
   pour découvrir serveurs + statut (URI plex.direct à cert valide), **la saisie manuelle restant la
   voie principale**. Voir §4.6.
8. ~~Progression en retour au serveur~~ — **TRANCHÉ (2026-12-04)** : **oui, renvoyée au serveur**
   (`/:/timeline`). Voir §4.14.

> ✅ **Toutes les questions sont tranchées et la revue builder-check est intégrée (2026-12-04).**
> Le design Plex est complet, en attente de validation utilisateur avant le plan d'implémentation.

---

## 8. Prochaines étapes

1. Concevoir les écrans ⬜ un par un (maquettes companion), en terminant chaque bloc par
   « qu'est-ce qui cloche / manque ».
2. Trancher les questions ouvertes §7.
3. Quand le design est complet : **revue builder-check** puis passage au plan d'implémentation
   (`writing-plans`), puis construction par l'équipe **DevRed1140-iOS** (dev → préflight CI
   Doctor GO/NO-GO → devops), avec validation CI (device obligatoire si le chemin VLC réel bouge).

---

## 9. Références

- `CLAUDE.md` (section « Spécification produit par écran » → bullet « Plex »).
- `Sources/PeachTVPlus/UI/HomeView.swift` (`SectionTabs` — où s'ajoute le 5ᵉ onglet).
- `Sources/PeachTVPlus/UI/MainShell.swift` (barre d'onglets du bas, inchangée).
- `Sources/PeachTVPlus/Media/MediaProvider.swift` (contrat source, futur `PlexProvider`).
- `docs/PORT-SPEC.md`, `docs/security.md`, `docs/design-system.md`.
