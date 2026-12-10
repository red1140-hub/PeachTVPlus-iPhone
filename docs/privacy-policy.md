# Politique de confidentialité — PeachTV+ (iOS/iPadOS)

*Dernière mise à jour : 2026-12-10. Brouillon à héberger sur une URL publique (exigée par
App Store Connect et par la revue). Adapté de la politique Android, aligné sur la **loi 25**
(Québec) et le **RGPD**.*

## En bref

PeachTV+ est un **lecteur** de flux IPTV au protocole Xtream Codes. L'app **n'héberge aucun
contenu** : elle lit uniquement les flux du **serveur que vous fournissez**. Nous (l'éditeur)
**ne collectons, ne transmettons et ne stockons aucune donnée personnelle** sur nos serveurs —
nous n'avons d'ailleurs aucun serveur. **Aucun suivi publicitaire, aucune analyse tierce.**

## Données traitées, et où elles restent

| Donnée | Usage | Où elle est stockée | Transmise à un tiers ? |
|---|---|---|---|
| Identifiants Xtream (serveur, utilisateur, mot de passe) | se connecter à **votre** serveur | **Trousseau (Keychain)** chiffré de l'appareil | Non — uniquement vers **votre** serveur, et en HTTPS sauf si vous autorisez le HTTP |
| Lien de playlist M3U (peut contenir un jeton ou des identifiants) | charger **vos** chaînes Direct | **Trousseau (Keychain)** chiffré de l'appareil, jamais en clair ailleurs | Non — uniquement vers **votre** fournisseur, en HTTPS sauf si vous autorisez le HTTP |
| Cache catalogue (chaînes, films, séries, EPG) | navigation/recherche hors-ligne | base locale chiffrable, **exclue de la sauvegarde iCloud** | Non |
| Favoris, positions de lecture, chaînes masquées | confort d'usage | base locale | Non |
| Fichiers téléchargés | lecture hors-ligne | stockage local de l'app | Non |
| Consentement HTTP par serveur | garde-fou « HTTPS d'abord » | `UserDefaults` (aucun secret) | Non |
| Serveurs Plex (adresse, jeton d'accès par serveur) et jeton de compte plex.tv *(facultatifs)* | parcourir **votre** bibliothèque Plex | **Trousseau (Keychain)** chiffré de l'appareil | Jeton d'accès : uniquement vers **votre** serveur Plex. Jeton de compte : vers plex.tv (découverte des serveurs) et, **seulement si vous activez l'option ci-dessous**, vers le service de métadonnées de Plex |
| Option « Biographie des acteurs (Plex) » | afficher bio, dates et photo d'un acteur | `UserDefaults` (un simple oui/non, aucun secret) | Voir la section suivante |

Aucune de ces données ne quitte votre appareil, sauf les **requêtes vers le serveur IPTV que
vous configurez** (indispensables pour lire les flux). Nous n'y avons aucun accès.

## Fiches d'acteurs Plex (option, désactivée par défaut)

Si vous utilisez Plex et activez **Réglages > Plex > « Biographie des acteurs (Plex) »**, l'ouverture
d'une fiche acteur envoie à **Plex** (service de métadonnées `discover.provider.plex.tv`, même
fournisseur que plex.tv) : **l'identifiant de la personne** (fourni par votre serveur) et **le jeton
de votre compte Plex** que vous avez choisi de mémoriser, ainsi que l'identifiant aléatoire de
l'appareil que l'app utilise déjà pour plex.tv. **Rien d'autre** : ni jeton de serveur, ni adresse ou
nom de serveur, ni titres regardés, ni contenu de votre bibliothèque. En retour, l'app reçoit la
biographie, les dates et la photo de l'acteur ; elles sont gardées **en mémoire seulement** (jamais
écrites sur le disque) et disparaissent à la fermeture de l'app ou avec « Effacer les données Plex ».
Sans cette option, ou sans jeton de compte mémorisé, **aucun appel** n'est fait à ce service : la fiche
n'affiche que la photo et les titres de votre bibliothèque. La photo d'un acteur peut être chargée
depuis un domaine plex.tv, sans jeton. Quand vous lisez un flux via le relais de Plex, le trafic transite
par l'infrastructure de Plex, soumise à sa propre politique de confidentialité.

## Ce que nous **ne** faisons **pas**

- Aucun compte chez nous, aucune inscription.
- Aucun identifiant publicitaire, aucun pistage, aucun SDK d'analyse ou de pub.
- Aucune revente de données (il n'y en a aucune à revendre).

## Permissions

- **Réseau** : lire les flux et le catalogue de votre serveur.
- **Stockage local** : cache + téléchargements hors-ligne.
- Pas d'accès à la localisation, aux contacts, au micro, à la caméra ni aux photos.

## Suppression de vos données (loi 25)

Tout est local. Vous effacez tout à tout moment :
- **Retirer une liste** supprime ses favoris, chaînes masquées et téléchargements.
- **Se déconnecter** (retirer la dernière liste) efface **l'intégralité** du cache et les
  identifiants du trousseau.
- Désinstaller l'app supprime toutes ses données.

## Sécurité

Identifiants au **Trousseau** chiffré ; **HTTPS par défaut**, le HTTP n'étant utilisé qu'après
votre **consentement explicite par serveur** (révocable dans les Réglages) ; aucune vérification
TLS désactivée.

## Enfants

L'app ne cible pas les enfants et ne collecte aucune donnée les concernant.

## Contact

*(À compléter : adresse courriel de support publiée dans la fiche App Store.)*
