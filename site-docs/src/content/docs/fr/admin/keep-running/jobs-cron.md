---
title: "Tâches de fond et cron"
description: "Exécutez la file de tâches de fond et les neuf tâches cron, et réglez les relances, les baux et les horaires."
type: how-to
audience: [operator]
features: [AUT-04, AUT-05, AUT-10]
verified_at: a49bd82
sidebar:
  order: 2
---

Les webhooks doivent atteindre leurs destinataires, les exports doivent
finir, et les vieilles données doivent être purgées — pendant que
personne ne regarde. Facet exécute ce travail lui-même, dans deux
moteurs à l’intérieur du processus backend. La file de tâches est une
table PostgreSQL ; une boucle worker prend en charge les lignes dues et
exécute un gestionnaire pour chacune. L’ordonnanceur cron déclenche les
tâches de maintenance sur un horaire. Tous deux démarrent avec le serveur, et
aucun ne demande de logiciel supplémentaire.

## Quand l’utiliser

- Vous voulez savoir quelles tâches de fond tournent et quand.
- Une tâche échoue ou reste `running`, et vous devez la récupérer.
- Vous réglez les relances, les baux, la taille de lot, ou un horaire cron.

## Avant de commencer

- Toutes les clés `jobs:` et tous les horaires cron sont lus au
  démarrage. Toute modification nécessite un redémarrage.
- Le worker tourne dans chaque instance backend. Deux workers ne prennent
  jamais la même ligne : la prise en charge verrouille les lignes avec
  `FOR UPDATE SKIP LOCKED`.
- Le worker garde une clé de vivacité dans Redis par instance. La passe de baux la lit pour détecter un worker mort.

## Étapes

### 1. Suivre une ligne de tâche

Une ligne dans `background_jobs` est une unité de travail. La ligne
n’est pas un document et n’a pas de journal d’événements. Elle traverse
quatre états :

*Une ligne de tâche, de la mise en file à l’état terminal.*

<!-- d2
direction: down
pending: pending
running: running
succeeded: succeeded {class: ok}
failed: failed {class: danger}

pending -> running
running -> succeeded
running -> failed
running -> pending: retry
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/c8f16496-light.svg" alt="Diagram" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/c8f16496-dark.svg" alt="Diagram" loading="lazy" />
</div>

- Quand un worker prend en charge la ligne, elle passe de `pending` à
  `running` et un bail démarre.
- Une tentative qui échoue alors qu’il reste des tentatives la ramène à
  `pending`, avec un délai avant qu’elle soit de nouveau due.
- Une tentative en échec au plafond de relances la marque `failed`
  définitivement.
- La passe de baux ramène aussi les lignes `running` abandonnées à
  `pending`, ou à `failed` quand elles dépassent le plafond.

### 2. Connaître les types de tâches

Le serveur enregistre un gestionnaire par type :

| Type | Ce qu’il fait |
| --- | --- |
| `webhook_delivery` | Envoie un POST de webhook signé. Les relances suivent la configuration du webhook. |
| `document_export` | Exporte les documents d’un doctype. Tourne une fois, bail long. |
| `document_import` | Importe des documents. Tourne une fois, bail long. |
| `domain_export` | Exporte un bundle de domaine portable. Tourne une fois, bail long. |
| `domain_import` | Importe un bundle de domaine portable. Tourne une fois, bail long. |
| `package_install` | Installe un package marketplace. Tourne une fois, bail long. |
| `package_upgrade` | Met à jour un package marketplace installé vers une nouvelle version. Tourne une fois, bail long. |
| `package_uninstall` | Supprime un package marketplace installé. Tourne une fois, bail long. |
| `doctype_reproject` | Reprojette chaque document en direct d’un doctype. Tourne une fois, bail long. |
| `doctype_migrate_ahead` | Exécute une migration de doctype en avance sur le chemin de migration paresseux. Tourne une fois, bail long. |

La politique par défaut autorise 5 tentatives par tâche. Une tentative
qui échoue alors qu’il reste des tentatives repasse à `pending` après un
délai : 10, 60, 300, puis 1800 secondes entre les quatre relances. Les
types de tâches longs définissent `max_attempts: 1` sur leurs propres
lignes : l’appelant corrige l’entrée et soumet à nouveau. Une ligne de
tâche peut définir ses propres limites à la mise en file.

### 3. Régler la file

La section `jobs:` optionnelle contient les réglages de la file :

| Clé | Valeur par défaut | Signification |
| --- | --- | --- |
| `poll_interval_s` | `5.0` | Attente au repos entre deux passes de prise en charge. |
| `lease_ttl_s` | `60` | Durée pendant laquelle une ligne prise en charge reste `running` avant que la passe la remette en file. |
| `long_lease_ttl_s` | `3600` | La durée de bail que les types de tâches longs définissent pour leurs propres lignes. |
| `batch` | `32` | Maximum de lignes prises en charge par passe. |
| `sweep_interval_s` | `30.0` | Cadence de la passe de baux et de l’actualisation de vivacité. |
| `retention_days` | `30` | Les lignes terminées depuis plus de ce nombre de jours sont purgées. |
| `enabled` | `true` | `false` ne démarre aucun worker ; les mises en file insèrent toujours des lignes. |

### 4. Connaître la récupération après un arrêt brutal

Deux détecteurs permettent une nouvelle exécution propre après un arrêt brutal :

- La passe de baux tourne à chaque `sweep_interval_s`. Elle remet en
  file les lignes `running` dont le bail a expiré ou dont l’instance
  propriétaire est morte.
- Le contrôle de vivacité marque l’instance comme active dans Redis à
  chaque cycle de la passe de baux. La clé reste valide 120 secondes : trois
  cycles manqués ne suffisent donc jamais à déclarer morte une instance
  vivante.

Une ligne abandonnée au-delà de son plafond de relances passe à l’état
terminal `failed` avec l’erreur `job abandoned — worker lost`. Une
tâche qui échoue en boucle ne peut pas être remise en file indéfiniment.

### 5. Séparer la mise en file du travail, au besoin

Avec `jobs.enabled: false`, le worker ne démarre jamais, mais les mises
en file insèrent toujours des lignes. Un autre processus avec le worker
activé les prend en charge. Utilisez cela pour garder le travail de tâches
hors d’une instance.

### 6. Connaître les tâches cron

Une fibre d’ordonnanceur par processus déclenche neuf tâches
enregistrées. Chaque déclenchement prend d’abord un bail dans Redis sur
l’occurrence planifiée, si bien que celle-ci s’exécute exactement une fois
sur le cluster. Une erreur Redis empêche le déclenchement ; l’occurrence
suivante réarme le mécanisme.

`facet cron:list` imprime cette table à partir de votre
configuration — ID de tâche, clé d’horaire, expression et prochain
déclenchement (UTC) :

```text
task id                   schedule key                 expression     next run (UTC)
sidecar.reconcile         sidecar.reconcile_cron       0 */1 * * *    2026-11-26 15:00:00 UTC
artifact.grant_prune      artifact.grant_prune_cron    0 5 * * *      2026-11-27 05:00:00 UTC
tombstone.content_prune   tombstone.prune_cron         15 4 * * *     2026-11-27 04:15:00 UTC
secrets.prune             secrets.prune_cron           45 4 * * *     2026-11-27 04:45:00 UTC
assistant.turn_sweep      assistant.turn_sweep_cron    */5 * * * *    2026-11-26 14:55:00 UTC
assistant.usage_prune     assistant.usage_prune_cron   30 4 * * *     2026-11-27 04:30:00 UTC
mutations.compaction      mutations.compaction_cron    45 3 * * *     2026-11-27 03:45:00 UTC
webhook.reconcile         webhook.reconcile_cron       7 */1 * * *    2026-11-26 15:07:00 UTC
event.lag_check           event.lag_check_cron         */10 * * * *   2026-11-26 15:00:00 UTC
```

La commande ne lit que la configuration — pas de base, pas de Redis.
Une expression refusée par l’analyseur est signalée sur sa ligne, et la
commande se termine avec le code `1` : le serveur refuse de démarrer pour
la même erreur.

Ce que fait chaque tâche :

| ID de tâche | Passe |
| --- | --- |
| `sidecar.reconcile` | Remet en file les passes sidecar orphelines. |
| `artifact.grant_prune` | Détruit les lignes de liens de téléchargement éphémères expirées après `artifact.grant_prune_days`. |
| `tombstone.content_prune` | Efface les payloads des documents supprimés après `tombstone.content_retention_days`. Uniquement un nettoyage du stockage — l’historique d’audit est conservé. |
| `secrets.prune` | Détruit les emplacements de secrets expirés et les lignes de staging. |
| `assistant.turn_sweep` | Marque `interrupted` les tours d’assistant `running` périmés. |
| `assistant.usage_prune` | Détruit les lignes d’usage de l’assistant au-delà de la fenêtre. |
| `mutations.compaction` | Compacte les mutations plus anciennes que `mutations.retention_days` en un instantané par document. La profondeur du retour arrière correspond à cette fenêtre. |
| `webhook.reconcile` | Répare l’étape de mise en file des webhooks à partir du journal `mutations`, dans la fenêtre `webhook.reconcile_window_hours`. |
| `event.lag_check` | Avertit avant qu’un groupe de consommateurs lent ne perde des entrées lors du nettoyage du stream. |

:::tip
Les horaires nocturnes sont volontairement décalés : compactage à 03:45, puis
les purges à 04:15, 04:30, 04:45 et 05:00. Gardez cet espacement quand
vous en déplacez une.
:::

## Exemple

Un fragment de configuration complet. Il montre les valeurs par défaut de
la file et chaque horaire cron avec sa valeur par défaut :

```yaml
jobs:
  poll_interval_s: 5.0
  lease_ttl_s: 60
  long_lease_ttl_s: 3600
  batch: 32
  sweep_interval_s: 30.0
  retention_days: 30
  enabled: true

sidecar:
  reconcile_cron: "0 */1 * * *"

artifact:
  grant_prune_cron: "0 5 * * *"

tombstone:
  prune_cron: "15 4 * * *"

secrets:
  prune_cron: "45 4 * * *"

assistant:
  turn_sweep_cron: "*/5 * * * *"
  usage_prune_cron: "30 4 * * *"

mutations:
  compaction_cron: "45 3 * * *"

webhook:
  reconcile_cron: "7 */1 * * *"

event:
  url: !env FACET_REDIS_URL
  lag_check_cron: "*/10 * * * *"
```

## Dépannage

**Une tâche reste `running` plus longtemps que prévu.**

Le gestionnaire tourne peut-être encore : les types de tâches longs
utilisent un bail de 3600 secondes. Sinon, le worker s’est arrêté. La passe
remet la ligne en file au premier cycle de la passe après l’expiration du bail.
Attendez un `sweep_interval_s` après `lease_ttl_s`.

**Une tâche a échoué avec `job abandoned — worker lost`.**

La ligne a dépassé son plafond de relances pendant qu’elle était
abandonnée. Relancez le travail ; la file ne relancera plus la ligne.

**Une livraison de webhook échoue.**

Lisez le journal d’appels du webhook — voir
[Webhooks](/fr/build/model/automation/webhooks/). Les relances de
transport suivent les valeurs `max_attempts` et `backoff_seconds` du
webhook, pas les valeurs par défaut de la file.

**Deux instances ont exécuté la même passe cron.**

Le bail de l’occurrence planifiée se trouve dans Redis. Pointez chaque
instance vers la même base Redis, afin que le bail utilise une clé distincte
pour chaque occurrence.

**Un changement d’horaire ne fait rien.**

Les horaires sont lus au démarrage. Redémarrez le backend après avoir
édité le fichier.

## Voir aussi

- [Réglages système](/fr/admin/configure/system-settings/) — quels réglages s’appliquent sans redémarrage et lesquels sont lus au démarrage.
- [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) — les métriques de tâches et de cron à surveiller.
- [Rétention : ce qui est conservé](/fr/admin/history/retention/) — les fenêtres que le compactage et les purges appliquent.
- [Webhooks](/fr/build/model/automation/webhooks/) — la tâche de livraison que la file exécute.
- [Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/) — le bus que le contrôle de retard surveille.
- Documentation interne sur GitHub : [jobs.md](https://github.com/wearefacet/facet/blob/master/doc/backend/jobs.md), [cron.md](https://github.com/wearefacet/facet/blob/master/doc/backend/cron.md).
