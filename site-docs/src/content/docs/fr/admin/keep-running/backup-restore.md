---
title: "Sauvegarde et restauration"
description: "Sauvegardez les quatre emplacements d’état de Facet et vérifiez qu’une restauration fonctionne avant d’en avoir besoin."
type: how-to
audience: [operator]
features: [PLT-03, PLT-04]
verified_at: eee55a2
sidebar:
  order: 6
---

Le disque qui porte votre volume PostgreSQL vient de tomber en panne,
ou une mauvaise mise à niveau a rendu les données inutilisables. Ce qui
vous sauve, c’est la sauvegarde prise avant — et Facet ne la prend pas
pour vous. Facet ne fournit aucune fonctionnalité de sauvegarde : aucune
commande de sauvegarde, aucun dump planifié, aucune récupération à un
instant donné. La sauvegarde et la restauration sont le travail de
l’opérateur, par conception. PostgreSQL a déjà les outils ; Facet conserve
son état dans des emplacements que vous pouvez sauvegarder avec ces outils.

Cette page indique exactement ce qu’il faut protéger, ce que fournit
l’installation conteneurisée livrée et comment vérifier qu’une
restauration fonctionne.

## Avant de commencer

- [Exécuter avec des conteneurs](/fr/admin/install/containers/) — les volumes et les montages que cette page protège.

## Quoi sauvegarder

Quatre éléments stockent l’état. Perdez-en un seul, et une partie de
l’installation disparaît définitivement.

| Quoi | Emplacement | Raison |
| --- | --- | --- |
| PostgreSQL | Le volume `pg-data` (ou votre base managée) | L’état durable : chaque document, chaque ligne d’historique, chaque emplacement de secret, les comptes, les rôles, les paramètres. Redis ne contient que des réactions — rien à sauvegarder. |
| Magasin d’artefacts | Le volume `artifact-store`, ou votre bucket S3 | Les fichiers téléversés et les bundles générés sont stockés hors de la base, par conception. |
| Fichiers de configuration | `config.{env}.yml`, plus tout fichier `.env` à côté | Le fichier est la seule source de vérité de la configuration d’exécution. |
| Secrets | La clé maîtresse du magasin de secrets, et les autres secrets d’environnement | La base stocke des secrets scellés avec AES-256-GCM sous cette clé. La clé se trouve uniquement dans votre environnement. |

Deux de ces éléments méritent un examen plus proche.

**La clé maîtresse du magasin de secrets permet de lire les secrets
après une restauration. Elle est aussi nécessaire au démarrage.**
Hachages de mots de passe, identifiants API, graines TOTP — chaque
secret stocké se trouve dans le magasin de secrets PostgreSQL. Les
secrets `sealed` sont chiffrés avec AES-256-GCM sous
`secrets.master_key`. La configuration de production livrée lit cette
clé dans l’environnement : `master_key: !env FACET_SECRETS_MASTER_KEY`.
Restaurez une base sans la clé qui chiffre ses secrets scellés : chaque
emplacement scellé reste alors illisible — les connexions échouent, les
webhooks perdent leurs identifiants. Sauvegardez la clé à côté du dump, dans un emplacement
dont les modes de défaillance diffèrent de ceux de l’hôte de la base. La même règle
couvre les autres secrets d’environnement dont le déploiement a besoin,
comme `JWT_SIGNING_KEY`.

**Redis est un bus de réactions, pas un stockage durable.**
Les événements, les verrous de shard et les baux cron passent par lui ;
PostgreSQL conserve l’état durable. La perte d’un jeu de données Redis
entraîne la perte de réactions transitoires, pas de données — les
consommateurs se réparent seuls ou sont réparés. Ne consacrez pas
d’efforts de sauvegarde à Redis ; consacrez-les à PostgreSQL.

## Ce que fournit l’installation livrée

La pile Docker Compose de production définit quatre volumes nommés :
`pg-data`, `redis-data`, `caddy-data` et `artifact-store`. Le contenu
d’un volume survit aux redémarrages des conteneurs — c’est tout ce
qu’un volume fait, ce n’est pas une sauvegarde. L’exemple de
configuration backend raccorde le magasin d’artefacts au volume
`artifact-store` à `/data/store`. Pointez `artifact.storage` vers S3 si
votre outillage de sauvegarde couvre déjà le stockage objet.

L’outillage de sauvegarde PostgreSQL fonctionne sans changement.
Utilisez `pg_dump` pour les dumps logiques, `pg_basebackup` ou les
instantanés du fournisseur pour les copies physiques, et l’archivage
WAL pour la récupération à un instant donné. Facet utilise uniquement des
fonctions PostgreSQL standard, sans moteur de stockage personnalisé.

## Étapes

### 1. Sauvegarder PostgreSQL sur un calendrier

```sh
docker compose -f docker/compose.prod.yml exec -T postgres \
  pg_dump -U facet -Fc facet > facet-$(date +%F).dump
```

Testez d’abord la commande exacte sur votre déploiement : le nom du
service, l’utilisateur et le nom de la base dépendent de votre fichier
compose et de votre environnement. Stockez les dumps hors de la machine
— une sauvegarde sur le même disque que la base ne résiste à aucune panne.

### 2. Sauvegarder le magasin d’artefacts

Pour l’adaptateur de système de fichiers, copiez ou synchronisez le
répertoire du magasin comme pour tout arbre de fichiers.
Pour S3, utilisez la réplication ou le versionnage de votre bucket.
Alignez la cadence sur la fréquence des téléversements.

### 3. Sauvegarder la configuration et les secrets

Gardez une copie de `config.{env}.yml` et du fichier `.env` qui contient
les secrets d’environnement — `FACET_SECRETS_MASTER_KEY` avant tout. Ils
changent rarement ; sauvegardez-les à chaque changement, et rangez-les
où seuls les opérateurs peuvent les lire.

### 4. Vérifier la restauration avant d’en avoir besoin

Une sauvegarde que vous n’avez jamais restaurée est un espoir, pas une
sauvegarde. Faites un essai sur une machine jetable :

1. Démarrez un PostgreSQL vide et un magasin d’artefacts vide.
2. Restaurez le dump de la base, puis le contenu du magasin
   d’artefacts.
3. Restaurez le fichier de configuration et les secrets
   d’environnement, clé maîtresse incluse.
4. Démarrez la pile. Le point d’entrée exécute
   `facet migrate && facet seed:core` — les deux sont sûrs sur une base
   existante et à jour.
5. Vérifiez que `GET /Healthcheck` répond `200`, connectez-vous avec un
   compte réel, et ouvrez un document avec une entrée d’historique.

Ces cinq étapes constituent tout le test. Notez leur durée ; elle
représente votre temps de récupération réel et doit figurer dans votre
plan de continuité.

### 5. Effectuer la restauration réelle

Exécutez les mêmes cinq étapes sur les machines de production. Deux
avertissements :

- N’exécutez pas `db_reset`. Il supprime la base, la recrée et réapplique
  les migrations — il détruit les données que vous restaurez.
- Laissez les migrations s’exécuter au démarrage. Si la sauvegarde précède
  la version actuelle, le point d’entrée applique les migrations au schéma
  restauré au démarrage ; c’est normal et sûr.

## Ce que Facet ne fournit pas

Soyez explicite, car un auditeur posera la question :

- Le produit ne fournit ni commande de sauvegarde ni tâche de sauvegarde
  planifiée.
- Facet ne fournit aucune récupération à un instant donné ; si vous en
  avez besoin, configurez vous-même l’archivage WAL sur PostgreSQL.
- La pile ne fournit aucune réplication inter-régions.

Le groupe [Maintenir Facet opérationnel](/fr/admin/keep-running/)
couvre tout ce que le produit exécute pour vous ; la récupération après
perte de données n’est pas sur cette liste.

## Voir aussi

- [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) — le contrôle à lancer en premier après toute restauration.
- [Mettre à niveau Facet](/fr/admin/keep-running/upgrades/) — la règle d’instantané avant annulation sur laquelle cette page s’appuie.
- [Exécuter avec des conteneurs](/fr/admin/install/containers/) — les volumes et les montages que cette page protège.
- [Passer en production](/fr/admin/install/production/) — la liste de contrôle qui vous mène ici avant la mise en service.
