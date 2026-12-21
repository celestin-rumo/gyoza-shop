# Sauvegardes, restauration et retour à une version antérieure

Ce document dit ce qui est sauvegardé, où, quand, et comment revenir en arrière. Il se termine par la procédure de test, à refaire avant chaque mise en production importante et au moins une fois par trimestre.

> **Les workflows tournent depuis `main`.** Le workflow **Ops** (la nuit, et ses opérations à la demande) et la sauvegarde avant chaque déploiement n'existent pour GitHub qu'une fois `ops.yml` et `deploy.yml` sur `main`. Avant cela, aucune sauvegarde n'est prise automatiquement : seuls les scripts lancés à la main sur le serveur (« En ligne de commande sur le serveur ») fonctionnent.

## Ce qui est sauvegardé

Une sauvegarde contient tout ce qui ne se reconstruit pas depuis le code :

- **la base PostgreSQL** (`db.dump`, `pg_dump` au format custom) : comptes, clients, commandes, produits, packs, stock et, depuis la v2, créneaux, matières premières et sessions de production. Elle est relue en fin de sauvegarde, et une sauvegarde qui ne se relit pas est refusée ;
- **un manifeste** (`manifest.txt`) : environnement, date, image du backend et de la base, la version qui tournait (`backend_revision`, le commit, et `backend_version`, lus dans les labels de l'image : le tag `staging` ou `latest` bouge à chaque déploiement), dernière migration Flyway, nombre de lignes des tables principales ;
- **les sommes de contrôle** (`SHA256SUMS`).

Le projet n'a **pas de volume de fichiers envoyés** : il n'y a pas d'`uploads.tar.gz`, la base est tout ce qu'il y a à garder.

Une sauvegarde s'écrit dans un dossier `<nom>.partial` et ne prend son nom qu'à la toute fin, sommes de contrôle comprises. Une sauvegarde qui échoue en chemin s'efface d'elle-même. Une sauvegarde tuée net (panne, délai du workflow dépassé) laisse un `.partial` : `list`, `verify`, `restore`, la rétention et la copie hors serveur ne le voient pas, et la sauvegarde suivante le retire une fois qu'il a plus de deux heures (`PARTIAL_MAX_MINUTES`). `restore latest` ne peut donc jamais tomber sur une sauvegarde à moitié écrite.

Les **rôles** PostgreSQL ne sont pas dans un `pg_dump`. La base n'accorde de droits à aucun autre rôle que le sien : il n'y en a aucun à recréer (`ROLES_SQL` vide dans `scripts/ops/env.sh`).

Ce qui n'est **pas** dans une sauvegarde, parce que ça vit ailleurs :
- le code et les images Docker, sur GitHub et ghcr.io ;
- les secrets, dans les secrets GitHub ;
- les sessions de connexion : elles vivent dans la mémoire du backend, tout redémarrage déconnecte tout le monde.

Ces sauvegardes contiennent des données personnelles (noms, adresses, e-mails, commandes, empreintes de mots de passe). Sur le serveur, elles ne sont lisibles que par l'utilisateur du runner GitHub (le dossier s'appelle `/home/infra-edge/…`, mais ce n'est pas un utilisateur). Hors du serveur, elles ne partent que chiffrées.

## Où

| Emplacement | Contenu |
|---|---|
| Serveur : `/home/infra-edge/backups/gyoza-shop/<production\|staging>/<date>-<étiquette>/` | toutes les sauvegardes, en clair, droits `700` |
| Hors serveur : kDrive (WebDAV), dossier `gyoza-shop/` | les mêmes, chiffrées par rclone (noms compris) — **à configurer**, voir plus bas |

Tant que la copie hors serveur n'est pas configurée, une panne du disque du serveur emporterait les données **et** leurs sauvegardes. Le workflow le rappelle à chaque nuit par un avertissement.

**Les anciennes sauvegardes.** Avant ce mécanisme, la branche `dev` portait un workflow `backup-database.yml` et une étape de sauvegarde dans `deploy.yml`, qui écrivaient des `daily-*.sql.gz` et des `predeploy-*.sql.gz` dans `/home/infra-edge/gyoza-shop/backups/` (et `/home/infra-edge/gyoza-shop-staging/backups/` pour la recette). Ils sont remplacés ; s'il reste des fichiers dans ces dossiers, rien ne les efface ni ne les fait tourner : à garder ou à retirer à la main. Ce sont des `pg_dump` en SQL compressé, qui se restaurent par `gunzip -c <fichier> | docker exec -i gyoza-database psql -U gyoza -d gyoza` sur une base vide.

## Quand

| Moment | Étiquette | Où c'est fait |
|---|---|---|
| Chaque nuit à 03:30 (été), les deux environnements, puis vérification à blanc et copie hors serveur | `nightly` | workflow **Ops**, planifié |
| Avant chaque déploiement en production | `release-vX.Y.Z` pour une version déployée par son tag, `pre-deploy` sinon | workflow **Deploy on Server** |
| Avant chaque déploiement de la recette | `pre-deploy` | workflow **Deploy on Server** |
| Avant chaque restauration ou retour en arrière | `pre-restore`, `pre-rollback` | scripts, automatiquement |
| À la demande | `manual` | workflow **Ops** → `backup` |

- **Rétention sur le serveur** : les 30 dernières sauvegardes par environnement, plus les 10 dernières `release-*`, et **aucune au-delà de 90 jours** (`RETENTION_DAYS`).
- **Rétention hors serveur** : 90 jours, réglable par la variable GitHub `OFFSITE_RETENTION_DAYS`.
- **Déploiement** : si la sauvegarde qui le précède échoue, il s'arrête avant de toucher aux conteneurs. La production reste alors sur la version d'avant.
- **Un environnement qui ne tourne pas** (pas de conteneur de base : premier déploiement, recette arrêtée) n'est pas une erreur : la sauvegarde dit qu'il n'y a rien à sauvegarder et s'arrête là.
- **Jamais deux à la fois** : un déploiement, la sauvegarde de la nuit et une opération Ops (restauration, retour en arrière…) du même environnement partagent un groupe de concurrence (`server-<dépôt>-<environnement>`) : le second attend la fin du premier, rien n'est annulé en cours de route. GitHub ne garde qu'un seul travail en attente par groupe : si deux déploiements arrivent pendant qu'un troisième tourne, seul le plus récent attend — et une sauvegarde de la nuit qui attendait derrière un déploiement peut céder sa place au déploiement suivant. Elle se relance alors à la main (Ops → `backup`).
- **Seule une poussée déploie, et seulement une poussée de branche** : `main` déploie la production (image `latest`), `dev` la recette (image `staging`). Une construction lancée à la main, pour une pull request **ou par un tag de version** publie ses images sans rien déployer. Pour les mettre en ligne, lancer **Deploy on Server** à la main avec leur tag (`image_tag` = `v2.0.0`) : la sauvegarde qui précède s'appelle alors `release-v2.0.0`.

**Protection des données (LPD).** Une donnée effacée de la production (un compte supprimé) survit dans les sauvegardes jusqu'à la fin de leur rétention, soit 90 jours au plus.

## Les fichiers

| Fichier | Rôle |
|---|---|
| `scripts/ops/env.sh` | **le seul propre au projet** : nom du projet (`PROJECT`), dossiers et conteneurs de chaque environnement, requêtes du manifeste, tables comptées, test de santé de l'API, pages demandées après un déploiement, rappel de fin de restauration |
| `scripts/ops/common.sh` | ce que tous les scripts partagent : dossier des sauvegardes, liste des sauvegardes terminées, volume, requête SQL |
| `backup.sh`, `verify.sh`, `restore.sh`, `list.sh`, `offsite.sh` | les opérations |
| `wait-api.sh` | attend l'API après une restauration ou un retour en arrière |
| `smoke.sh` | après chaque déploiement : demande les pages de `SMOKE_CHECKS` par le réseau docker, puis les redirections publiques de `SMOKE_REDIRECTS` |
| `.github/workflows/ops.yml` | la nuit et les opérations à la demande |
| `.github/workflows/deploy.yml` | le déploiement : sauvegarde, démarrage, `smoke.sh`, ménage des images |

Ces fichiers sont les mêmes dans tous les dépôts du serveur, `env.sh` et ce qui est marqué « PROPRE AU PROJET » dans `deploy.yml` mis à part : une correction s'y reporte telle quelle. Ici, trois choses sont propres au projet dans `deploy.yml` : l'étape « Write .env », la copie des scripts `scripts/fake-data` en recette, et la condition du déploiement de production (`main` seulement, pas les tags — voir « Quand »).

## Le workflow Ops

GitHub → Actions → **Ops (sauvegardes, restauration, retour en arrière)** → *Run workflow*. En ligne de commande : `gh workflow run ops.yml -f operation=… -f environment=…`.

| operation | Ce que ça fait | Champs |
|---|---|---|
| `backup` | Une sauvegarde maintenant | environment |
| `list` | Les sauvegardes : nom, taille, dernière migration, version | environment |
| `verify` | Restaure une sauvegarde **à blanc**, dans une base jetable, et recompte tout. Ne touche pas à l'environnement | environment, backup |
| `restore` | Remet une sauvegarde **et** lance la version qui va avec | environment, backup, version, confirm |
| `rollback` | Relance une version antérieure **sans toucher aux données** | environment, version, confirm |
| `offsite-push` | Copie hors serveur maintenant | environment |
| `offsite-pull` | Rapatrie une copie distante sur le serveur, puis la vérifie | environment, backup |

- **backup** : un nom de la liste, ou `latest`.
- **version** : un tag de version (`v1.2.1`) ou le sha complet d'un commit. Toutes les images portent le sha de leur commit ; c'est ce que `list` affiche dans sa dernière colonne quand la sauvegarde ne vient pas d'un tag de version.
- **Les tags d'image** publiés par **Build and Push Images** sur ghcr.io (`gyoza-frontend`, `gyoza-backend`) : `vX.Y.Z` (version), `main-<n>` et `dev-<n>` (constructions de branche), le sha complet du commit, et `latest` / `staging` qui bougent. Le workflow **Deploy on Server**, lancé à la main, accepte n'importe lequel dans `image_tag`.
- **confirm** : retaper le nom de l'environnement, sans quoi rien ne se passe.
- **Une restauration commence par une sauvegarde `pre-restore`** : on défait une restauration en restaurant celle-ci.

## Revenir à une version précédente

### Choisir l'opération

| Situation | Opération |
|---|---|
| Une version casse un écran ou un parcours, **les données sont saines**, et elle n'a pas migré la base | `rollback` vers la version précédente |
| Des données sont perdues ou abîmées : mauvaise manipulation, migration ratée | `restore` de la dernière sauvegarde saine, avec la version inscrite dans son manifeste |
| Revenir à l'état exact d'avant une mise en production | `restore` de la sauvegarde `pre-deploy` (ou `release-vX.Y.Z`) prise juste avant, avec la version **précédente** |

### Pas à pas, en production

1. **Repérer la version à relancer.** La liste des tags de version : `git tag --sort=-v:refname | head`, ou GitHub → Releases ; sinon le sha du commit de `main` d'avant.
2. **Si les données sont saines et le schéma inchangé** : Ops → `rollback`, environment `production`, version, confirm `production`. Une sauvegarde `pre-rollback` est prise d'abord, puis la version est relancée avec son propre fichier compose, et le workflow attend que l'API réponde.
3. **Si des données sont abîmées, ou si la version à quitter a migré la base** :
   - Ops → `list` pour choisir la sauvegarde ;
   - Ops → `verify` sur celle-ci ;
   - Ops → `restore`, avec backup = son nom, version = celle que `list` affiche pour cette sauvegarde (`backend_revision` du manifeste), confirm `production`.
4. **Contrôler de vrais écrans** : `https://gyoza.celestinrumo.ch`, `/nos-gyozas`, une commande d'essai, une connexion, `/admin`.
5. **Corriger en avant.** Un retour en arrière dure jusqu'au prochain déploiement de `main`, qui relance `latest`. On corrige sur `dev`, on teste en recette, puis on fusionne.

### Une version antérieure ne tourne pas toujours sur un schéma plus récent

Les migrations Flyway de la v2 ne font pas qu'ajouter : elles ajoutent des colonnes **obligatoires** aux commandes (mode de retrait, date, heures, type) et en retirent d'autres. Une version v1 lancée sur ce schéma démarre (elle ne valide pas le schéma), répond pour le catalogue, mais **ne peut plus enregistrer de commande**. Revenir de la v2 à la v1 passe donc par `restore` de la sauvegarde prise avant le déploiement, pas par `rollback`. Entre deux versions v2, un `rollback` vaut tant que la plus récente n'a pas ajouté de migration qui supprime ou rend obligatoire ; à dire dans les notes de version.

## Après une restauration

Une restauration remet la base à l'heure de la sauvegarde. Pour la période entre la sauvegarde et la restauration :

- **Les commandes passées entre-temps** sont perdues. Le site n'encaisse rien en ligne : il n'y a pas d'argent à rembourser, mais il faut prévenir les personnes concernées pour qu'elles commandent à nouveau.
- **Les comptes créés entre-temps** sont perdus : la personne s'inscrit à nouveau.
- **Le stock** revient à sa valeur du moment de la sauvegarde : le recompter (et, en v2, les lots des sessions de production).
- **Les créneaux** ouverts ou fermés entre-temps reviennent à leur état d'avant.

## La copie hors serveur (kDrive)

La copie part chaque nuit, chiffrée par rclone. kDrive ne voit que des noms et des contenus illisibles, et le serveur ne garde aucun fichier de configuration : tout vient des secrets GitHub.

**Mise en place, une fois :**

1. **Dans kDrive** : créer un dossier dédié aux sauvegardes, puis un **mot de passe d'application** dans les paramètres du compte Infomaniak. Jamais le mot de passe du compte.
2. **Relever l'adresse WebDAV** du kDrive : `https://<identifiant>.connect.kdrive.infomaniak.com/<dossier>`. L'identifiant est visible dans l'adresse du kDrive.
3. **Choisir une phrase de chiffrement longue**, et un second secret de chiffrement, puis les ranger **hors du serveur**, dans un gestionnaire de mots de passe. Sans eux, les copies sont illisibles, y compris pour nous.
4. **Poser les secrets GitHub** :

   | Secret | Valeur |
   |---|---|
   | `OFFSITE_WEBDAV_URL` | l'adresse WebDAV |
   | `OFFSITE_WEBDAV_USER` | l'identifiant (e-mail du compte Infomaniak) |
   | `OFFSITE_WEBDAV_PASS` | le mot de passe d'application |
   | `OFFSITE_CRYPT_PASSWORD` | la phrase de chiffrement |
   | `OFFSITE_CRYPT_SALT` | le second secret |

   Facultatif : la variable `OFFSITE_RETENTION_DAYS` (90 par défaut).
5. **Éprouver** : Ops → `offsite-push` (recette), puis `offsite-pull` d'une sauvegarde de la liste. Le pull vérifie la copie rapatriée.

**Récupérer sans le serveur** : si le serveur est perdu, on installe rclone ailleurs et on le configure avec les mêmes valeurs (une destination WebDAV, et une destination `crypt` sur `remote:gyoza-shop`). Cela permet de lister les copies, de les rapatrier, puis de les restaurer sur un nouveau serveur avec `restore.sh`.

## Le test

À faire **en recette**, au moins une fois par trimestre et avant toute mise en production qui touche aux migrations. Le journal de chaque étape (Actions) garde la trace du test.

1. **Sauvegarder** : Ops → `backup`, staging. Noter le nom (fin du journal : `BACKUP=…`).
2. **Vérifier à blanc** : Ops → `verify`, staging, backup = ce nom. Le journal recompte les tables et termine par `VERIFIED=…`.
3. **Changer quelque chose** : sur `https://staging.gyoza.celestinrumo.ch`, créer un compte de test et passer une commande.
4. **Revenir à une version antérieure** : Ops → `rollback`, staging, version = le sha d'un commit plus ancien de `dev` (sans migration entre les deux), confirm `staging`. Vérifier que l'API répond et que la commande de test est **toujours là** : un retour en arrière ne touche pas aux données.
5. **Restaurer** : Ops → `restore`, staging, backup = le nom de l'étape 1, version = le sha actuel de `dev`, confirm `staging`. Vérifier que l'API répond, que le compte et la commande de test ont **disparu**.
6. **Défaire la restauration** : restaurer la sauvegarde `pre-restore` créée à l'étape 5. Le compte de test revient.
7. **Copie hors serveur** (une fois configurée) : `offsite-push`, puis `offsite-pull` de la sauvegarde de l'étape 1.
8. **Remettre la recette en ordre** : Ops → `rollback`, staging, version = le sha actuel de `dev`, ou pousser `dev`.

### Dernier test

| Date | Où | Résultat |
|---|---|---|
| 21.12.2026 | hors serveur, conteneurs jetables (« Tester les scripts sans serveur »), image de production du backend | Base remplie par l'API (produits, compte, commandes) ; sauvegarde, vérification à blanc, liste, destruction puis restauration (données revenues, l'API répond) ; `smoke.sh` ; `offsite.sh` sans secrets. Échecs éprouvés : base vide refusée, sauvegarde qui échoue en chemin (aucun dossier laissé), sauvegarde tuée par `kill -9` (un `.partial` que ni `list` ni `restore latest` ne prennent, retiré par la rétention), sommes de contrôle fausses, rétention 30 + 10 + 90 jours. Les workflows eux-mêmes ne se répètent pas hors de GitHub. |

Pour un retour en arrière vers une image qui n'est plus sur le serveur, il faut pouvoir la tirer de ghcr.io : le workflow s'y connecte avec son propre jeton ; à la main, il faut un jeton `read:packages`.

## Tester les scripts sans serveur

Chaque valeur d'`env.sh` se surcharge par l'environnement. On peut donc éprouver les scripts sur des conteneurs jetables, sans toucher à rien :

```bash
docker network create t-net
docker run -d --name t-staging-database --network t-net --network-alias database \
  -e POSTGRES_DB=gyoza -e POSTGRES_USER=gyoza -e POSTGRES_PASSWORD=gyoza postgres:17
docker run -d --name t-staging-backend --network t-net -e DB_URL=jdbc:postgresql://database:5432/gyoza \
  -e DB_USERNAME=gyoza -e DB_PASSWORD=gyoza -e ADMIN_EMAIL=admin@test.local -e ADMIN_PASSWORD=changeme-test <image du backend>
# le backend crée le schéma et les produits au démarrage ; passer une commande par l'API
export BACKUP_ROOT=/tmp/backups CONTAINER_PREFIX=t
scripts/ops/backup.sh staging manual
scripts/ops/verify.sh staging latest
CONFIRM=staging scripts/ops/restore.sh staging <nom>
```

`CONTAINER_PREFIX=t` suffit à renommer les conteneurs attendus (`t-staging-database`, `t-staging-backend`, `t-staging-frontend`) ; `PROJECT` renomme les dossiers et la base jetable de `verify.sh` (`<projet>-verify-…`). Les pages de `smoke.sh` se demandent sur un autre réseau avec `SMOKE_NETWORK`.

Les échecs se répètent de la même façon : une base vide (`backup.sh` refuse et ne laisse aucun dossier), une sauvegarde tuée en chemin (`kill -9` pendant `backup.sh` : il reste un `.partial`, que `list.sh` ne montre pas et que `restore.sh … latest` ne prend pas), un fichier abîmé (`verify.sh` et `restore.sh` refusent sur les sommes de contrôle).

Avant de pousser une modification des scripts : `docker run --rm -v "$PWD":/mnt:ro -w /mnt koalaman/shellcheck:stable -x scripts/ops/*.sh` ne doit rien afficher.

Pour la copie hors serveur, un faux kDrive local suffit : `docker run -d -p 18099:8080 rclone/rclone:1.68 serve webdav /data --addr :8080 --user u --pass p`, avec `OFFSITE_WEBDAV_URL=http://172.17.0.1:18099`.

## En ligne de commande sur le serveur

```bash
# en tant qu'utilisateur du runner, depuis un clone du dépôt ou une copie de scripts/ops :
# git archive origin/main scripts/ops | ssh <serveur> 'mkdir -p /tmp/gyoza-ops && tar x -C /tmp/gyoza-ops'
scripts/ops/backup.sh production manual
scripts/ops/list.sh production
scripts/ops/verify.sh production latest
CONFIRM=staging scripts/ops/restore.sh staging 20261221-013000-nightly   # laisse le backend arrêté
# puis lancer la version voulue : IMAGE_TAG dans .env, docker compose pull && up -d, scripts/ops/wait-api.sh staging
```
