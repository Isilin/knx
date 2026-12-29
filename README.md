# KNX — Kessler & Nomura Exchange

La place boursière des corporations de Dreadcast : la cote quotidienne, l'historique de chaque
entreprise et les estimations que le jeu ne publie pas (âge, CA réel). Produit : `PRODUCT.md` ·
brief de design : `docs/brief-knx.md`.

## Stack

Vite+ (dev, build, tests, lint, format) · TypeScript 7 · React 19 · React Router 8 · API Hono
(`server/`) · PostgreSQL (forge-pg en production, Neon pour les previews, PGlite en local et en
test) · connexion par dc-auth · GitHub Actions, Coolify, Vercel.

## Démarrer

```bash
pnpm install                            # ou : vp install
KNX_LOCAL_AS=76113 pnpm dev:api:local   # API sur PGlite, port 3001
vp dev                                  # http://localhost:5173, /api relayé vers le port 3001
```

`pnpm dev:api:local` sert l'API sur un Postgres en mémoire (PGlite), migré et rempli avec
l'historique du tableur ; tout est perdu à l'arrêt. `KNX_LOCAL_AS=<id Dreadcast>` connecte d'office
chaque requête en administrateur, dc-auth n'étant pas joignable en local. `pnpm dev:api` sert la
même API sur la base de `.env.local` (`vercel env pull` : Neon). `API_PROXY_TARGET` envoie `/api`
vers un autre déploiement.

| Commande | Rôle |
|---|---|
| `vp check` | format (Oxfmt), lint (Oxlint) et types (TypeScript 7) |
| `vp test` | tests du domaine et de l'API (Vitest, PGlite) |
| `vp build` | build du front dans `dist/` |
| `pnpm build:server` | serveur et CLI admin dans `dist-server/` (`vp pack`) |
| `pnpm import:sheet` | régénère l'historique depuis le tableur |

## Données

- `src/domain/` : parsing du rapport, estimation de l'âge, CA réel, indicateurs, contrôle des
  relevés. Tout le calcul vit là, testé.
- `scripts/import-sheet.ts` : lit l'export `.xlsx` du tableur historique (valeurs uniquement) et
  écrit `server/db/seeds/001_sheet.sql`.
- **Fiches et vies.** Une vie (`companies`) va de la fondation d'une corporation à sa fermeture :
  âge, CA moyen, CA réel, indicateurs et risque se calculent par vie, comme dans le jeu. Un nom
  absent puis revenu, ou dont le chiffre retombe à 0, ouvre une nouvelle vie ; une vie fermée ne
  rouvre pas. Une corporation détruite puis refondée sous le même nom garde sa **fiche**
  (`company_profiles` : adresse, sceau, logo, consortium, secteur, masquage, historique) : la fiche
  montre toutes ses vies sur une frise continue, coupée à chaque destruction, et ses indicateurs
  portent sur la vie en cours. À la publication, une refondation ou un retour sous un ancien nom
  est proposé au rattachement (coché par défaut) ; décoché, c'est une corporation distincte.
- Fiche : logo, consortiums, secteur et date de fondation se modifient depuis la page de la
  corporation (opérateurs) ; la liste des consortiums se gère sur la page Relevés.
- **Consortiums datés.** Une corporation peut quitter son consortium et en rejoindre un autre :
  l'appartenance est une suite de périodes (`consortium_memberships` : du jour d'entrée inclus au
  jour de départ exclu ; une seule à la fois). La fiche affiche le consortium du dernier relevé,
  l'historique écrit chaque mouvement, et tout chiffre lu par consortium dans le temps prend
  l'appartenance de la date du relevé (`consortiumOn`, `src/domain/market.ts`). Supprimer un
  consortium efface aussi ses périodes. L'historique de
  chaque fiche mêle faits lus dans les relevés, renommages enregistrés à la publication et
  évènements saisis. Les évènements de marché (une règle du jeu, une faille) se gèrent sur la page
  Relevés : chacun s'affiche dans l'historique de toutes les corporations cotées à sa date et sur
  les graphiques.
- Notation de l'Agence impériale : un opérateur note une corporation depuis sa fiche (« Noter »).
  KNX remplit les critères qu'il sait lire (croissance, trésorerie, rentabilité, équipe), l'Agence
  apprécie les autres ; la catégorie (Ω, α, ß, Γ, Δ, ε) et l'indice de confiance se calculent en
  direct. Une notation publiée est figée ; pour la corriger, la retirer et noter à nouveau. Barèmes,
  pondérations et seuils : `RATING_METHOD` dans `src/domain/rating.ts` (méthode `v3` : la
  rentabilité compte les salaires estimés comme gardés ; tant que les salaires du barème
  dépasseraient les recettes, elle attend un audit des salaires ; pour une maison au salaire
  audité, KNX propose le niveau du critère Salaires, selon le minimum vital et la part du barème
  du secteur réglés avec la valeur KNX, et l'Agence peut le corriger).
  La cote affiche la note (colonne et filtre), la page Marché sa répartition et les dernières
  notations. Une note passe « sous surveillance » quand, depuis sa publication, la recalculer sur
  le dernier relevé changerait sa catégorie, ou après un changement de DG, une fermeture, une sortie
  hors CA et salaires d'un quart du disponible, un capital au-delà de 30 M¢ ou un évènement de
  marché ; elle est
  « à revoir » au-delà d'un trimestre (`WATCH_RULES`, `src/domain/agency.ts`). La page Relevés liste
  les notations à revoir.
- **Secteurs.** La cote complète se filtre par secteur (puces, ou le secteur sous chaque nom) ;
  ses filtres vivent dans l'adresse (`/corporations?secteur=banque&groupe=armacham&statut=actives`),
  qu'on peut partager. Deux colonnes : le poids de la corporation dans les recettes de son secteur
  sur 30 jours, et l'écart de sa dynamique à la médiane du secteur (une médiane plutôt qu'une
  somme : un pic de recettes, presque gratuit à fabriquer en jeu, ne déplace pas la référence).
  La fiche montre son rang dans le secteur, ses concurrents côte à côte et sa part du secteur dans
  le temps ; cette part n'est tracée qu'aux relevés où les corporations classées font au moins
  90 % des recettes du marché, les secteurs des corporations fermées n'étant pas tous connus
  (`src/domain/sectorStats.ts`).
- **Salaires.** Le jeu prélève les salaires dans la trésorerie chaque nuit ; le DG n'est pas payé.
  KNX les estime : effectif payé (employés − 1) × salaire en vigueur, sur la moyenne des deux
  relevés. Le salaire est celui de référence du secteur (réglages de la valeur KNX, barème tiré du
  relevé de tous les salaires du 17 avril 2026), sauf pour une vie dont l'Agence a audité le
  salaire moyen, ou dont la direction l'a déclaré (« Modifier la fiche » → Salaires, table
  `company_wage_figures`) : un chiffre vaut depuis sa date jusqu'au suivant, le premier couvre
  aussi les jours d'avant. Le pont de trésorerie de la fiche sépare ainsi les salaires des autres
  flux (retraits, achats, apports), que listent les « principaux autres flux », la frise et la
  veille des notations (`src/domain/wages.ts`).
- **Page Secteurs** (`/secteurs`), sur le dernier relevé : les secteurs côte à côte sur une mesure
  au choix (recettes, corporations, effectif, capital, recette par employé et recettes rapportées
  au capital, ces deux dernières en médiane des corporations actives) ; la concentration de chaque
  secteur (indice de Herfindahl, concurrents équivalents, leader et sa part) ; le tableau
  secteur × consortium. La carte du marché se regroupe aussi par secteur ou par consortium.
  S'y ajoutent la contribution de chaque secteur à la croissance (recette par jour des 30 ou 90
  derniers jours face à la fenêtre précédente, en cascade) et les régimes des secteurs (activité
  et dynamique médianes, avec leur chemin sur trois mois).
- **Page Consortiums** (`/consortiums`) : la course des consortiums (recette réelle cumulée, chaque
  corporation comptant pour le consortium dont elle était membre le jour où elle a encaissé), leur
  contribution à la croissance, un portefeuille par consortium (membres, dépendance au premier,
  secteurs, mouvements datés, anciens membres) et l'effet consortium : membres et indépendantes
  comparés chacun à la médiane de son secteur, puis la recette avant et après chaque adhésion ou
  départ daté (`src/domain/groupHistory.ts`). Tant qu'aucune adhésion n'est datée, chaque
  consortium compte ses membres actuels sur tout l'historique ; la page le signale.
- **Page Études** (`/etudes`), lectures exploratoires (`src/domain/studies.ts`) : la filière de
  production en trois étages, usines → boutiques et bars → ateliers (`SUPPLY_CHAIN` : recettes
  semaine par semaine, et pour chaque maillon la corrélation des variations selon le décalage ;
  technopôles, banques et agences immobilières hors chaîne), le choc de chaque évènement de marché par secteur (capital avant et après,
  corporations au-delà de 30 M¢, recettes autour), les quartiers × secteurs, et la qualité des
  recettes (rétention du profil de risque, salaires compris, médiane par secteur, corporations
  tenues sous le seuil de piratage ou à salaires à auditer écartées). Des pistes, pas des verdicts : chaque section dit ses limites.
- Corporations masquées : une corporation qui n'est pas une entreprise de joueurs (MJ Immo, tenue
  par les MJ) se masque depuis la page Relevés. Elle disparaît de la cote, des graphiques, des
  décomptes et des parts de marché, mais ses lignes restent lues et publiées avec chaque relevé ;
  les rangs restent ceux imprimés par le jeu.

```bash
node scripts/import-sheet.ts "data/source/Données entreprises.xlsx" \
  --report "data/source/releves/2026-11-13.txt=2026-11-13"
```

`data/source/` est ignoré par git : on n'y versionne pas l'export brut.

### Corporations détruites : l'historique des versions du tableur

Les colonnes des corporations détruites ont été supprimées du tableur au fil du temps ; leurs
relevés ne vivent plus que dans l'historique des versions. L'API Drive n'en liste que quelques
révisions consolidées, mais l'export accepte tous les numéros de révision (une suite d'entiers,
environ 12 700 en novembre 2026).

1. Dans le tableur : Extensions → Apps Script, coller `scripts/sheet-versions.gs`, ajouter le
   service **Drive API**, lancer `scanRevisions` et autoriser l'accès. Le script parcourt
   « Chiffre quotidien » de 50 en 50 révisions, repère chaque colonne qui disparaît (ou est vidée
   puis recréée), cherche par dichotomie la dernière révision où elle est intacte et n'exporte que
   celles-là. Il s'arrête avant la coupure des 6 minutes et se relance seul (déclencheur) jusqu'à
   « Terminé » ; `scanStatus` dit où il en est, `resetScan` repart de zéro.
2. Télécharger le dossier Drive « KNX — révisions du tableur » et l'extraire dans
   `data/source/versions/`.
3. Relancer l'import avec les versions :

```bash
node scripts/import-sheet.ts "data/source/Données entreprises.xlsx" \
  --report "data/source/releves/2026-11-13.txt=2026-11-13" \
  --versions data/source/versions \
  --backfill server/db/backfill/20261117_corporations_detruites.sql   --renames server/db/backfill/20261118_renommages.sql
```

L'import compare chaque version à la suivante : une colonne disparue (ou vidée puis recréée sous
le même nom, au moins trois chiffres perdus) est récupérée dans son dernier état, sans ses zéros
de fin. Une colonne dont les chiffres continuent sous un autre nom est un renommage : l'ancien nom
devient un ancien nom de la fiche (Hypercore, puis Kessler Distribution™ → NeuroCore Systems).
Il affiche les colonnes récupérées, les chiffres en conflit, les fiches à plusieurs vies et les
anciens noms : à relire avant de publier. Un homonyme sans lien avec son prédécesseur se déclare
dans `SEPARATE_NAMESAKES` (`scripts/import-sheet.ts`). `--backfill` écrit le SQL qui ajoute ces
vies et ces anciens noms à une base déjà remplie, sans toucher au reste ; `--renames` écrit les
changements de nom datés (moment où l'en-tête a changé), qui s'affichent dans l'historique des
fiches ; ce second fichier peut être rejoué sans doublon.

## Déploiement

- **Production** : `https://knx.isilinbn.fr`, une image Docker sur forge (Coolify, VPS Hetzner),
  base `knx` dans le Postgres partagé `forge-pg` (sauvegardée chaque nuit vers B2). L'image se
  construit sur GitHub Actions, jamais sur le serveur ; au démarrage elle applique les migrations
  en attente (`DB_MIGRATE=1`). Variables Coolify : `DATABASE_URL`, `DC_AUTH_CLIENT_ID`,
  `DC_AUTH_CLIENT_SECRET`, `DC_AUTH_COOKIE_SECRET` (32 caractères au moins), `KNX_ORIGIN`,
  `KNX_CORS_ORIGINS`.
- **Branches** : gitflow. Les PR visent `develop` ; `main` ne reçoit que les versions publiées.
  Fusionner la PR de release-please sur `develop` étiquette la version, avance `main` et déploie
  (`.github/workflows/release-please.yml` puis `deploy-prod.yml`). Release-please ne tourne que si
  la variable de dépôt `RELEASES_ENABLED` vaut `true`. « Deploy prod » se lance aussi à la main avec
  une étiquette (retour arrière) ou une branche. Secrets : `COOLIFY_URL`, `COOLIFY_TOKEN`,
  `COOLIFY_APP_UUID`.
- **PR et versions** : les PR sont fusionnées en squash, avec leur titre pour message de commit.
  Ce titre est un commit conventionnel en anglais (`feat: …`, `fix: …`, `perf: …`, `feat!: …`
  pour un changement cassant), vérifié par `pr-title.yml` ; il donne la version et la ligne du
  CHANGELOG. `chore:`, `ci:`, `docs:`, `test:`, `refactor:` et `build:` n'y figurent pas. On ne
  pousse jamais sur `main` et aucune PR ne ramène `main` dans `develop`. Correctif urgent : une PR
  `fix:` vers `develop`, puis la PR de release. Les migrations ne vont qu'en avant : elles doivent
  rester compatibles avec la version précédente, pour qu'un retour arrière reste possible.
- **Previews** : Vercel, une seule fonction (`api/server.ts`) pour toute l'API. L'intégration Neon
  donne à chaque branche Git sa base ; le build la migre, la remplit avec l'historique tant qu'elle
  est vide et rend administrateurs les personnages de `PREVIEW_ADMIN_IDS`
  (`server/db/preview-setup.ts`). Connexion par le client dc-auth `knx-dev`. `neon-cleanup.yml`
  supprime les bases des branches effacées (secret `NEON_API_KEY`, variable `NEON_PROJECT_ID`), et
  `preview-cleanup.yml` leurs previews, en ne gardant que la dernière de chaque branche vivante
  (secret `VERCEL_TOKEN`, variables `VERCEL_PROJECT_ID` et `VERCEL_TEAM_ID`).
  La production Vercel ne sert plus qu'une redirection de `knx-lac.vercel.app` vers
  `knx.isilinbn.fr`.
- **Comptes** : ceux de dc-auth (`https://dc-auth.isilinbn.fr`), partagés par les outils
  Dreadcast ; l'identifiant est l'id du personnage. Tout compte est investisseur dès sa première
  connexion. Les administrateurs de KNX se gèrent avec la CLI de l'image :
  `node dist-server/admin.js admin:grant <id>`, `admin:revoke <id>`, `admin:list`.
- **Base** : `server/db/migrations/`, en SQL écrit à la main. `0000_baseline` reprend le schéma de
  l'ère Supabase avec un shim (rôles `anon` et `authenticated`, `auth.uid()` lu dans les claims que
  le serveur pose à chaque requête) : policies RLS et fonctions SQL restent telles quelles. Une
  nouvelle migration : un fichier SQL et une entrée dans `meta/_journal.json`.

## API du module de jeu

Le userscript (projet séparé) envoie le rapport du jour à `POST /api/v1/releves` avec une clé
`Authorization: Bearer knx_…`. L'envoi attend dans Relevés, comparé au relevé précédent, jusqu'à ce
qu'un opérateur le publie ou le rejette. Contrat complet : `docs/api-module-jeu.md`.

- `server/feature/module/` : les deux points d'entrée, montés dans l'API Hono, testés.
- `src/domain/ingest.ts` : validation du relevé reçu ; la base refait les mêmes contrôles.
- Les fonctions SQL `ingest_snapshot` et `api_key_status` vérifient la clé du module elles-mêmes.

## CI

`.github/workflows/ci.yml` lance `vp check --deny-warnings`, `vp test`, `vp build` et `vp pack` sur
chaque push vers `develop` ou `main` et chaque pull request, puis construit l'image et la teste sans
base, puis sur un Postgres 18 provisionné comme forge-pg.

## Plus tard

- Rattacher ou détacher une vie d'une fiche depuis le site (aujourd'hui : à la publication, ou
  dans `SEPARATE_NAMESAKES` pour l'historique).

- Indices (général, par groupe, par secteur).
- Module de jeu : envoyer le texte brut du rapport (`{ date, report }`) et le lire côté KNX ; corriger
  un envoi dans l'éditeur avant publication ; pastille du nombre d'envois en attente.
