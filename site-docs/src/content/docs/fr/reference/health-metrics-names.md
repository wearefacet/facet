---
title: Noms des sondes et métriques
description: Chaque champ de sonde de santé et chaque nom de métrique exposés par le serveur.
audience: [operator]
features: [PLT-06, PLT-07]
type: reference
sidebar:
  order: 17
verified_at: 86d0f869
---

> Généré depuis `src/http/healthcheck.cr`, `src/event/loss.cr`, `src/event/consumer_health.cr` et `src/metrics.cr` par `make gen-docs-health-metrics`. Ne modifiez pas ce fichier à la main.

Vous configurez une sonde de disponibilité ou une alerte Prometheus et vous devez connaître les noms exacts des champs et des métriques. Les tableaux listent tout ce que renvoient `GET /Healthcheck`, `GET /Healthcheck/live` et `GET /metrics`. La page [Supervision](/fr/admin/keep-running/monitoring/) explique comment configurer les sondes et effectuer la collecte sur l’endpoint ; cette page donne la liste exhaustive des noms que les générateurs lisent dans les sources.

Le serveur expose deux sondes et un endpoint de collecte :
- `GET /Healthcheck` vérifie que le service est prêt.
- `GET /Healthcheck/live` vérifie que le service répond.
- `GET /metrics` fournit le format d’exposition texte Prometheus 0.0.4.

Les deux sondes répondent sans authentification. `GET /Healthcheck` répond HTTP 503 quand une dépendance est injoignable ou qu’un consommateur de flux est dégradé.

## Sonde de santé

`GET /Healthcheck` renvoie tous les champs ci-dessous. Dans un chemin, `[]` désigne une entrée du champ tableau : la sonde renvoie une entrée de pool par pool de base de données. Elle renvoie aussi une entrée de consommateur par groupe de consommateurs de flux et une entrée de réplique par base avec une réplique de lecture. `GET /Healthcheck/live` ne renvoie que les deux champs `live.*`.

| Champ | Signification |
|---|---|
| `database.error` | La première erreur de pool, quand un pool est défaillant. |
| `database.pools[].database` | Le nom de l’entrée de base de données dans la table de routes. |
| `database.pools[].error` | L’erreur levée par ce pool, quand il est défaillant. |
| `database.pools[].role` | Le rôle du pool : rw ou ro. |
| `database.pools[].status` | ok quand ce pool répond à la sonde SELECT 1. |
| `database.status` | ok quand chaque pool répond à la sonde SELECT 1. |
| `event_lag.max_lag` | Le plus grand retard de groupe de consommateurs observé lors de la dernière vérification du retard. |
| `event_loss.messages_dropped` | Messages perdus lors de leur distribution à cause d’erreurs du gestionnaire depuis le démarrage du processus. |
| `event_loss.publish_events_dropped` | Événements perdus à cause de vidages du tampon de publication en échec depuis le démarrage du processus. |
| `event_loss.publish_flush_failures` | Échecs de vidage du tampon de publication depuis le démarrage du processus. |
| `events.consumers[].consecutive_failures` | Tours de boucle échoués consécutivement pour ce consommateur. |
| `events.consumers[].last_error` | Le dernier message d’erreur signalé par ce consommateur. |
| `events.consumers[].last_success_at` | Heure RFC-3339 du dernier tour de boucle réussi du consommateur. |
| `events.consumers[].name` | Le nom du groupe de consommateurs de flux. |
| `events.consumers[].restarts` | Redémarrages supervisés de ce consommateur depuis le démarrage du processus. |
| `events.status` | ok, in_process avec le gestionnaire interne au processus, ou degraded quand un consommateur signale des échecs consécutifs. |
| `redis.error` | L’erreur Redis, quand la sonde échoue. |
| `redis.status` | ok quand Redis répond, in_process avec le gestionnaire interne au processus, error quand Redis est injoignable. |
| `replica[].database` | Le nom de l’entrée de base de données à laquelle cet état de disjoncteur se rapporte. |
| `replica[].ro_fallback` | True tant que le disjoncteur de cette entrée est ouvert — les lectures utilisent le pool de secours en lecture seule à l’URL principale. |
| `service.env` | La valeur APP_ENV au démarrage du processus. |
| `service.instance_id` | Un identifiant d’instance par démarrage ; il correspond au journal de démarrage et aux détenteurs de shard-lock dans Redis. |
| `status` | ok quand toutes les dépendances fonctionnent, degraded sinon ; HTTP 200 renvoie ok, HTTP 503 renvoie degraded. |
| `live.status` | Toujours ok tant que le processus répond. |
| `live.uptime_seconds` | Secondes écoulées depuis le démarrage du processus. |

## Métriques

Le tableau liste chaque nom de métrique du catalogue du registre avec son type d’exposition. Le même registre présente aussi tout nom non catalogué comme un compteur avec une ligne d’aide générique ; le catalogue ci-dessous contient tous les noms documentés.

| Nom | Type | Signification |
|---|---|---|
| `facet_active_accounts` | gauge | Comptes actifs dans la fenêtre demandée. Pour l’ensemble du locataire : agréger avec max. |
| `facet_artifact_bytes` | gauge | Taille totale en octets des artefacts actifs. Pour l’ensemble du locataire : agréger avec max. |
| `facet_artifacts` | gauge | Nombre d’artefacts actifs. Pour l’ensemble du locataire : agréger avec max. |
| `facet_assistant_tokens_total` | counter | Tokens de l’assistant écrits dans le registre d’utilisation, par direction et par indicateur d’estimation. Par processus : agréger avec sum. |
| `facet_build_info` | gauge | Identité de compilation, toujours 1. Par processus : agréger avec sum. |
| `facet_consumer_consecutive_failures` | gauge | Tours de boucle échoués consécutivement par groupe de consommateurs de flux. |
| `facet_consumer_restarts_total` | counter | Redémarrages supervisés de fibres par groupe de consommateurs de flux depuis le démarrage du processus. |
| `facet_cron_task_failures_total` | counter | Déclenchements de tâches cron ayant levé une exception, par identifiant de tâche. |
| `facet_cron_task_lease_skips_total` | counter | Distributions de tâches cron ignorées parce qu’une autre instance détient le bail de tick, par identifiant de tâche. |
| `facet_cron_task_runs_total` | counter | Déclenchements de tâches cron terminés sans exception, par identifiant de tâche. |
| `facet_db_checkout_total` | counter | Retraits de connexions mutualisées, par entrée de base de données et rôle de pool (rw/ro). |
| `facet_db_poisoned_discards_total` | counter | Connexions mutualisées rejetées lors de leur libération parce qu’une réponse était encore en file d’attente sur leur socket (jeu de résultats abandonné). |
| `facet_db_read_route_total` | counter | Décisions de routage en lecture, par cible (ro/rw) et motif. Émises uniquement quand une réplique de lecture est configurée. |
| `facet_db_replica_healthy` | gauge | 1 quand le dernier relevé du filigrane de la réplique est récent, 0 sinon. |
| `facet_db_replica_lag_bytes` | gauge | Position WAL primaire moins position de rejeu de la réplique, en octets, lors du dernier échantillon. |
| `facet_db_replica_wait_seconds` | histogram | Secondes pendant lesquelles une lecture a attendu que la réplique rejeue son LSN minimal. |
| `facet_db_ro_fallback` | gauge | 1 tant que le disjoncteur de la réplique est ouvert — les lectures utilisent le pool de secours en lecture seule à l’URL principale. |
| `facet_event_lag_max` | gauge | Retard maximal de groupe de consommateurs observé lors de la dernière passe de `Cron::EventLagCheck`. |
| `facet_event_loss_messages_dropped_total` | counter | Messages perdus lors de leur distribution à cause d’erreurs du gestionnaire depuis le démarrage du processus. |
| `facet_event_loss_publish_events_dropped_total` | counter | Événements perdus à cause de vidages du tampon de publication en échec depuis le démarrage du processus. |
| `facet_event_loss_publish_flush_failures_total` | counter | Appels `Event::Publisher.flush` en échec depuis le démarrage du processus. |
| `facet_events_published_total` | counter | Événements de ressources écrits dans les flux Redis par ce processus. |
| `facet_fiber_loop_errors_total` | counter | Tours de boucle de longue durée avec exception interceptée, par nom de fibre. |
| `facet_fiber_restarts_total` | counter | Redémarrages supervisés de fibres, par nom de fibre, depuis le démarrage du processus. |
| `facet_gc_heap_bytes` | gauge | Taille du tas GC de Crystal en octets. Par processus : agréger avec sum. |
| `facet_gc_heap_free_bytes` | gauge | Octets libres dans le tas GC de Crystal. Par processus : agréger avec sum. |
| `facet_gc_heap_max_bytes` | gauge | Plafond effectif du tas GC de Crystal en octets, ou 0 sans plafond. Par processus : agréger avec sum. |
| `facet_http_request_duration_seconds` | histogram | Durée des requêtes HTTP en secondes, par groupe de routes. Par processus : agréger avec sum. |
| `facet_http_requests_total` | counter | Requêtes HTTP traitées, par méthode, groupe de routes et classe de statut. |
| `facet_jobs_abandoned_total` | counter | Lignes de tâches en arrière-plan remises en file par le balayage des baux expirés, par type. |
| `facet_jobs_claimed_total` | counter | Lignes de tâches en arrière-plan prises en charge par le worker, par type. |
| `facet_jobs_enqueued_total` | counter | Lignes de tâches en arrière-plan insérées, par type. |
| `facet_jobs_failed_total` | counter | Tentatives de tâches en arrière-plan enregistrées comme échouées, par type. |
| `facet_jobs_succeeded_total` | counter | Tentatives de tâches en arrière-plan enregistrées comme réussies, par type. |
| `facet_messages_processed_total` | counter | Messages de flux distribués à un gestionnaire d’abonnement, par groupe de consommateurs. |
| `facet_metrics_collect_errors_total` | counter | Échecs des collecteurs de métriques lors de la collecte, par collecteur. Par processus : agréger avec sum. |
| `facet_process_start_time_seconds` | gauge | Horodatage Unix du démarrage de ce processus. Par processus : agréger avec sum. |
| `facet_write_inflight` | gauge | Transactions en lecture-écriture en cours sous le limiteur d’écriture. |
| `facet_write_limit_burst` | gauge | Taille de rafale configurée pour le limiteur d’écriture, par pod et par classe. Par processus : agréger avec sum. |
| `facet_write_limit_max_concurrency` | gauge | Plafond de concurrence configuré du limiteur d’écriture par pod. Par processus : agréger avec sum. |
| `facet_write_limit_rate` | gauge | Débit configuré du limiteur d’écriture par pod, en requêtes par seconde, par classe. Par processus : agréger avec sum. |
| `facet_write_limit_replicas` | gauge | Nombre de répliques configuré pour le limiteur d’écriture. Par processus : agréger avec sum. |
| `facet_write_mutations_total` | counter | Mutations validées par le limiteur d’écriture, par classe de requête. |
| `facet_write_throttle_wait_seconds` | histogram | Secondes pendant lesquelles un retrait en lecture-écriture a attendu le limiteur d’écriture, par classe de requête. |
| `facet_write_throttled_total` | counter | Requêtes interactives refusées avec WriteThrottled, par classe de requête. |

## Voir aussi

- [Supervision](/fr/admin/keep-running/monitoring/)