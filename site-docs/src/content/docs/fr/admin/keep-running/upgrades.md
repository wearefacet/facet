---
title: "Mettre à niveau Facet"
description: "Passez Facet à une nouvelle version, annulez une version sans risque, et arrêtez le backend sans couper le travail en cours."
type: how-to
audience: [operator]
features: [PLT-15, PLT-11]
verified_at: 340bce9
sidebar:
  order: 4
---

Une nouvelle version est sortie et l’installation a deux versions de
retard. La mise à niveau de Facet est volontairement sans surprise. Une
version est une nouvelle image de conteneur, et le point d’entrée migre le
schéma au démarrage. Une mise à niveau correspond à la récupération des
images, à un redémarrage et à un contrôle de santé. Un arrêt est aussi un
signal. Sur un signal, le backend cesse d’écouter sur ses ports et envoie une
trame de fermeture à chaque WebSocket. Il attend les requêtes en cours, puis
arrête ses sous-systèmes dans un ordre fixe.

## Ce qu’est une version

Les versions suivent `MAJOR.MINOR.PATCH`, avec `0.x` traité comme bêta. Le
projet est antérieur à 1.0 : une version peut contenir des changements de
rupture. `CHANGELOG.md` liste chaque version livrée et sa date. Chaque
version contient une section **Deployment notes** dans `CHANGELOG.md` ; lisez-la
avant de récupérer les images. Elle nomme les étapes que cette page ne peut
pas connaître à l’avance — une variable d’environnement requise, une valeur
par défaut modifiée ou l’obligation de récupérer à nouveau les images.

Les migrations de base de données respectent la règle de l’append-only et
contiennent des sections `-- DOWN` testées, si bien qu’un changement de
schéma peut être annulé avec `facet migrate:down`. C’est toute la politique
engagée aujourd’hui ; cette page ne promet rien de plus que ce que le
changelog et le code garantissent.

## Quand l’utiliser

- Vous passez une installation à un nouveau tag de version.
- Vous arrêtez ou redémarrez une instance backend.
- Vous vérifiez qu’un arrêt était propre.

## Avant de commencer

- Fixez un tag de version, par exemple `0.2.2`. Ne dépendez pas de `latest` en production — voir [Exécuter avec des conteneurs](/fr/admin/install/containers/).
- Lisez les **Deployment notes** de la version dans `CHANGELOG.md`.
- Prenez un instantané de la base avant d’annuler une migration. Une annulation exécute du DDL que seul un instantané peut défaire.
- Respectez la règle d’append-only : les fichiers de migration appliqués ne sont jamais modifiés, renumérotés ni fusionnés.

## Étapes

### 1. Passer à la nouvelle version

```sh
docker compose -f docker/compose.prod.yml pull
docker compose -f docker/compose.prod.yml up -d
```

La nouvelle image backend démarre et son point d’entrée exécute une
séquence :

```text
render config (when absent) → migrate → seed:core → server
```

Chaque étape est idempotente. L’étape de migration effectue trois
tentatives, puis le démarrage s’arrête.

L’étape `seed:core` réconcilie le corpus de seed livré avec la base. Une
version qui modifie un modèle `core.DocumentView` livré remplace la copie
stockée, même si quelqu’un l’a modifiée localement. Pour garder vos
modifications après une mise à niveau, créez votre propre vue au lieu de
modifier une vue livrée. Les vues que vous créez ne sont jamais modifiées. Si
un remplacement échoue, le démarrage écrit un avertissement et réessaie le
remplacement au démarrage suivant ; le serveur démarre quand même. Un échec
de création d’un document de seed manquant arrête le démarrage.

Après le démarrage, contrôlez la disponibilité :

```sh
curl -sf https://facet.example.tld/Healthcheck
```

### 2. Respecter les deux contraintes de schéma

- Le binaire embarque ses migrations à la compilation. Une image
  déployée n’a pas besoin de l’arbre `db/` sur disque, et un fichier de
  migration changé exige une reconstruction.
- Après la première version, la règle de l’append-only s’applique à
  `db/migrations/`.
  Ne modifiez, renumérotez ou fusionnez jamais un fichier qu’une base
  installée a appliqué.

Pour annuler une mise à niveau, annulez le schéma avec
`facet migrate:down` depuis un conteneur à usage unique de la nouvelle
image, après l’instantané. Les règles complètes d’application et
d’annulation sont dans
[Migrations de base de données](/fr/admin/keep-running/migrations/).

### 3. Connaître la séquence d’arrêt

Le gestionnaire intercepte `SIGTERM`, `SIGINT` et `SIGHUP` dès le
démarrage. Un signal déclenche cette séquence :

*Un signal, cinq étapes, code de sortie 0.*

<!-- d2
direction: down
signal: "Signal received"
listeners: "Listeners close"
websockets: "WebSockets get close frames"
inflight: "In-flight requests finish, max 30 s"
teardown: "Subsystem teardown in fixed order"
exit: "Exit 0" {class: ok}

signal -> listeners
listeners -> websockets
websockets -> inflight
inflight -> teardown
teardown -> exit
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/77baab5f-light.svg" alt="Signal received" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/77baab5f-dark.svg" alt="Signal received" loading="lazy" />
</div>

La séquence d’arrêt traite les sous-systèmes du plus récent au plus ancien :
cron, jobs, hooks, livraison de webhooks, passes sidecar, réplication,
abonnés au cache, diffusion WebSocket et gestionnaire d’événements en
dernier. Elle attend la fin du DDL d’index en arrière-plan avec une limite de
5 secondes, puis ferme les pools de base de données. Chaque étape
s’exécute même quand une étape précédente déclenche une exception. Un second
signal provoque une sortie immédiate : la séquence d’arrêt continue, mais
pas l’attente de fin des requêtes.

Sur un déploiement multi-instances, un arrêt propre libère immédiatement
les verrous de shard Redis. Une autre instance reprend les streams sans
attendre l’expiration des verrous.

### 4. Régler une période de grâce suffisante

L’application limite à 30 secondes l’attente de fin des traitements en
cours. Le gestionnaire de conteneurs tue le processus plus tôt si sa période
de grâce est plus courte. Docker Compose définit 10 secondes par défaut, et
le fichier compose livré ne l’augmente pas. Réglez cette période au-dessus
de cette limite :

```yaml
services:
  backend:
    stop_grace_period: 45s
```

## Exemple

Un guide complet de mise à niveau pour une installation Compose :

```sh
# 1. Lisez les Deployment notes de la version dans CHANGELOG.md.

# 2. Récupérez les images de la nouvelle version.
docker compose -f docker/compose.prod.yml pull

# 3. Recréez la pile. Le point d’entrée migre et réexécute l’initialisation des doctypes core.
docker compose -f docker/compose.prod.yml up -d

# 4. Contrôlez la disponibilité.
curl -sf https://facet.example.tld/Healthcheck

# 5. Plus tard, quand vous arrêtez le backend, confirmez l’arrêt propre dans les journaux :
#    la ligne "graceful shutdown complete" termine la séquence.
```

L’image effectue aussi son propre contrôle de santé sur
`http://127.0.0.1:3000/Healthcheck` toutes les 10 secondes. `docker ps`
montre l’état sans outillage supplémentaire.

## Dépannage

**Le gestionnaire de conteneurs tue le backend avant la fin de la séquence d’arrêt.**

La période de grâce est plus courte que l’attente de fin des traitements.
Réglez `stop_grace_period` à plus de 30 secondes, comme dans le fragment
ci-dessus.

**Le démarrage s’arrête après trois tentatives de migration.**

Lisez les journaux backend : une base injoignable ou un problème de
permissions est la cause habituelle. Corrigez la cause, puis lancez
`docker compose up -d` à nouveau.

**Vous devez annuler la partie schéma d’une mise à niveau.**

Prenez un instantané, puis lancez `facet migrate:down` depuis un
conteneur à usage unique de la nouvelle image. Voir
[Migrations de base de données](/fr/admin/keep-running/migrations/)
pour la syntaxe de cible et les garde-fous.

**`/Healthcheck` répond `503` après la mise à niveau.**

Lisez `database`, `redis` et `events` dans le corps — voir
[Santé, métriques et journaux](/fr/admin/keep-running/monitoring/).
Une migration en échec est identifiée dans les journaux backend.

## Voir aussi

- [Migrations de base de données](/fr/admin/keep-running/migrations/) — toutes les étapes d’application et d’annulation, et la règle UTC.
- [Exécuter avec des conteneurs](/fr/admin/install/containers/) — images, tags, et la chaîne de point d’entrée.
- [Passer en production](/fr/admin/install/production/) — le parcours de déploiement complet.
- [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) — les sondes que ce guide contrôle.
- [Versions](/fr/reference/changelog/) — le changelog qui fournit les notes de version.
- Documentation interne sur GitHub : [shutdown.md](https://github.com/wearefacet/facet/blob/master/doc/backend/shutdown.md), [migrations.md](https://github.com/wearefacet/facet/blob/master/doc/backend/migrations.md).
- [CLI facet](/fr/reference/cli-facet/)
