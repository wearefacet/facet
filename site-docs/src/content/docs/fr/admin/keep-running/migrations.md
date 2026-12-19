---
title: "Migrations de base de données"
description: "Appliquez et annulez les migrations de base de données, et gardez chaque session sur UTC."
type: how-to
audience: [operator]
features: [PLT-11]
verified_at: eee55a2
sidebar:
  order: 3
---

Une nouvelle version apporte un nouveau schéma, et le changement doit
être appliqué sans toucher les données. Facet gère ses propres migrations.
Le binaire lit chaque fichier de migration à la compilation et
l’embarque, si bien qu’un binaire déployé n’a pas besoin de l’arbre
`db/` sur disque. L’outil de migration applique les migrations en attente
selon l’ordre des noms de fichiers et consigne les fichiers appliqués dans
une table `_migrations`. La modification ou l’ajout d’un fichier de
migration impose une reconstruction.

## Quand l’utiliser

- Vous passez une installation à une nouvelle version.
- Vous devez annuler une migration.
- Vous connectez un client qui ne doit pas fausser les horodatages.

## Avant de commencer

- `DATABASE_URL` pointe vers la base cible.
- Prenez un instantané de la base avant d’annuler une migration. Une annulation exécute du DDL que la restauration d’un instantané peut annuler.
- Distinguez les deux séquences d’initialisation : `migrate` plus `seed:core` est sûr partout ; `db_reset` détruit la base.

## Étapes

### 1. Appliquer les migrations en attente

```sh
facet migrate
```

L’outil de migration trie les fichiers en attente par nom, applique la
section `-- UP` de chacun et enregistre le fichier dans `_migrations`. Les
fichiers déjà appliqués sont ignorés, si bien que la commande est idempotente.
Le point d’entrée du conteneur exécute
`facet migrate && facet seed:core` à chaque démarrage : trois
tentatives de migration, puis l’initialisation, puis le démarrage du serveur.

Après avoir exécuté uniquement `facet migrate` sur une base neuve, lancez
l’initialisation :

```sh
facet seed:core
```

Elle initialise les doctypes core et le registre des devises. Elle est
idempotente et sûre à chaque démarrage.

### 2. Annuler une migration au besoin

```sh
facet migrate:down            # annule la dernière migration appliquée
facet migrate:down 0008       # annule tout ce qui a été appliqué après 0008 ; 0008 reste appliqué
facet migrate:down --yes      # saute le prompt de confirmation
```

Règles :

- La cible prend le nom de fichier complet ou son préfixe numérique
  `NNNN`.
- Les migrations s’annulent par ordre inverse des noms de fichiers.
  Chaque annulation exécute la section `-- DOWN` du fichier et supprime
  sa ligne de `_migrations` dans une seule transaction, si bien que le
  schéma et la liste des migrations appliquées ne se contredisent jamais.
- La commande affiche le plan et demande une confirmation. Elle refuse
  d’afficher ce prompt quand stdin n’est pas un terminal : les
  scripts utilisent `--yes`.
- Le plan est validé avant toute exécution. Une cible inconnue, une
  cible non appliquée ou une migration sans section `-- DOWN` utilisable
  provoque un arrêt sans aucun changement.
- Une migration annulée se réapplique normalement au prochain
  `facet migrate`.

### 3. Suivre la règle d’append-only

Après la première version, la règle de l’append-only s’applique à
`db/migrations/`.
Ne modifiez, renumérotez ou fusionnez jamais une migration qu’une base
installée a appliquée.

La table de suivi explique cette règle. `_migrations` contient les noms
des fichiers appliqués. La modification d’un fichier désynchronise chaque
base déployée par rapport à l’historique du dépôt. Un binaire reconstruit
contient alors du SQL en contradiction avec son propre historique. La même
règle garantit la cohérence des migrations embarquées : le binaire et
l’historique doivent toujours correspondre.

### 4. Garder chaque session sur UTC

Chaque colonne d’horodatage stocke l’UTC sans marque de fuseau. Deux
mécanismes imposent le fuseau de la session :

1. L’application ajoute `TimeZone=UTC` aux options de chaque connexion
   du pool.
2. La migration `0001_document_store.sql` a défini le fuseau par défaut
   du rôle applicatif avec `ALTER ROLE CURRENT_USER SET timezone TO 'UTC'`.

Un client qui se connecte avec un autre rôle reçoit le paramètre par défaut
du serveur. Il doit définir lui-même `TimeZone=UTC`, dans les options de
connexion ou avec `ALTER ROLE ... SET`.

:::caution
Une session hors UTC ne corrompt pas les lectures, mais elle fausse les
écritures. Les valeurs par défaut de `now()` et les conversions
`text::timestamp` stockent l’heure locale, et PostgreSQL supprime le
décalage horaire sans avertissement. Définissez le fuseau sur chaque client
externe :
`psql`, outils BI, et scripts à usage unique.
:::

## Exemple

Une mise à niveau d’une version à la suivante sur une installation sous
conteneurs :

```sh
docker compose -f docker/compose.prod.yml pull
docker compose -f docker/compose.prod.yml up -d
```

La nouvelle image backend démarre, exécute ses migrations embarquées,
réexécute l’initialisation des doctypes core et démarre le serveur. Aucune
étape manuelle de schéma n’est nécessaire. Si le démarrage signale
l’échec de la migration après trois tentatives, lisez les journaux backend
et corrigez la cause avant de réessayer.

La procédure équivalente depuis les sources :

```sh
make build_release
facet migrate && facet seed:core
# puis redémarrez le processus serveur
```

## Dépannage

**`migrate:down` s’interrompt et ne change rien.**

La validation du plan a refusé la cible : nom de fichier inconnu, non
appliqué, ou pas de section `-- DOWN` utilisable. Aucune modification n’a
été appliquée.

**Une migration ne peut pas être annulée.**

Sa section `-- DOWN` manque ou est vide. Restaurez plutôt à partir d’un
instantané.

**Les horodatages sont décalés d’une durée fixe.**

Un client externe écrit avec une session hors UTC. Définissez
`TimeZone=UTC` pour ce rôle ou cette connexion, puis corrigez les
lignes décalées à partir d’un instantané ou d’une réimportation.

**Le démarrage du conteneur échoue à l’étape de migration.**

Le point d’entrée a effectué trois tentatives. Lisez les journaux backend : une
migration verrouillée, un problème de permissions, ou une base
injoignable sont les causes habituelles.

## Voir aussi

- [Mettre à niveau Facet](/fr/admin/keep-running/upgrades/) — le guide de mise à niveau qui exécute ces migrations.
- [Exécuter avec des conteneurs](/fr/admin/install/containers/) — la chaîne de point d’entrée qui exécute les migrations.
- [Premier démarrage et initialisation](/fr/admin/install/bootstrap/) — `migrate`, `seed:core` et `db_reset` en contexte.
- [Revenir en arrière sur un changement](/fr/admin/history/roll-back/) — le retour arrière de document, un mécanisme différent de l’annulation de schéma.
- [Modifier un domaine en direct sans risque](/fr/build/model/change-a-live-domain/) — le parcours côté auteur pour les changements de doctype.
- Documentation interne sur GitHub : [migrations.md](https://github.com/wearefacet/facet/blob/master/doc/backend/migrations.md), [cli.md](https://github.com/wearefacet/facet/blob/master/doc/backend/cli.md).
- [CLI facet](/fr/reference/cli-facet/)
