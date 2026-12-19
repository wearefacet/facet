---
title: "Santé, métriques et journaux"
description: "Configurez les sondes de disponibilité, lisez les compteurs de perte d’événements, collectez les métriques et réglez le traçage et les journaux."
type: how-to
audience: [admin, operator]
features: [PLT-06, PLT-07, PLT-08, PLT-09, AUT-01]
verified_at: 86d0f869
sidebar:
  order: 1
---

Facet est tombé et personne ne l’a remarqué — voici la défaillance que
cette page prévient. Le backend expose quatre surfaces
d’observabilité, et chacune répond à une question différente.
`/Healthcheck` répond à « puis-je servir du trafic maintenant ? ».
`/metrics` répond à « quelle est la charge et qu’est-ce qui échoue ? ».
Les traces répondent à « quelle étape était lente ? ». Les journaux
répondent à « que s’est-il passé exactement ? ». Les sondes, les
métriques et les journaux fonctionnent sans configuration. Le traçage
n’envoie rien tant que `OTEL_EXPORTER_OTLP_ENDPOINT` n’est pas configuré.

## Quand l’utiliser

- Vous configurez des sondes d’orchestrateur au backend.
- Vous collectez des métriques ou configurez des alertes.
- Vous envoyez des traces à un collecteur.
- Vous réglez le format et le niveau des journaux du déploiement.

## Avant de commencer

- Les sondes et `/metrics` se trouvent sur le port backend, sur le
  réseau privé. La passerelle publique ne transmet pas les requêtes vers
  `/metrics`. Le backend écoute sur `3000` ; la passerelle (Caddy) expose
  le port TLS, `3443` par défaut. Lancez les commandes sur le port privé
  depuis l’intérieur du réseau Docker, par exemple :

  ```sh
  docker compose -f docker/compose.prod.yml exec backend \
    curl -sf http://127.0.0.1:3000/Healthcheck
  ```

- Le traçage lit trois variables d’environnement OTLP standard. Elles
  sont l’unique exception délibérée à la règle du fichier de
  configuration : le shard OpenTelemetry les lit lui-même.

## Étapes

### 1. Configurer les sondes

| Route | Usage | Comportement |
| --- | --- | --- |
| `GET /Healthcheck` | Sonde de disponibilité | Vérifie chaque pool de base de données, Redis, et les consommateurs de stream. Répond `200` ou `503`. |
| `GET /Healthcheck/live` | Sonde de vivacité | Aucun contrôle de dépendance. Toujours `200` tant que le processus est vivant. |

N’utilisez `/Healthcheck` que comme sonde de disponibilité. La
santé des dépendances le fait osciller, et une boucle de redémarrage
n’aide personne. Utilisez `/Healthcheck/live` comme sonde de vivacité : il
n’échoue que quand le processus a disparu.

Le corps de disponibilité nomme la partie en échec. Celui-ci vient de
l’instance d’exemple en marche :

```json
{
  "status": "ok",
  "service": { "env": "dev", "instance_id": "06H1FKX674ASYAJJ3MRDZ84TX4" },
  "database": {
    "status": "ok",
    "error": null,
    "pools": [
      { "database": "main", "role": "rw", "status": "ok", "error": null }
    ]
  },
  "redis": { "status": "ok", "error": null },
  "events": {
    "status": "ok",
    "consumers": [
      {
        "name": "cg:hooks:equipment",
        "consecutive_failures": 0,
        "restarts": 0,
        "last_success_at": "2026-11-26T14:57:55Z",
        "last_error": null
      },
      {
        "name": "cg:webhooks:core",
        "consecutive_failures": 0,
        "restarts": 0,
        "last_success_at": null,
        "last_error": null
      }
    ]
  },
  "event_loss": {
    "publish_flush_failures": 0,
    "publish_events_dropped": 0,
    "messages_dropped": 0
  },
  "event_lag": { "max_lag": 0 },
  "replica": []
}
```

`service.instance_id` est un ID propre à chaque démarrage. Comparez-le
au journal de démarrage quand vous déboguez une instance parmi
plusieurs. Chaque champ a un sens documenté dans
[Noms des champs de santé et des métriques](/fr/reference/health-metrics-names/)
— la liste exhaustive des noms que cette page ne fait qu’échantillonner.

### 2. Lire les compteurs de perte d’événements

La livraison d’événements est au plus une fois, par conception — voir
[Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/)
pour la raison. L’objet `event_loss` rend visible la partie silencieuse :

| Clé | Compte |
| --- | --- |
| `publish_flush_failures` | Échecs des passes de vidage lors de la publication. |
| `publish_events_dropped` | Événements abandonnés lors de ces échecs de vidage. |
| `messages_dropped` | Messages abandonnés par un consommateur après une erreur de gestionnaire. |

Les compteurs sont dans le processus et se remettent à zéro au
redémarrage. Ils servent à observer le système, pas à tenir une comptabilité :
PostgreSQL porte l’état durable.

`event_lag.max_lag` est le plus grand retard de groupe de consommateurs
que la dernière passe de contrôle de retard a observé. La passe tourne
toutes les 10 minutes par défaut. Une valeur qui monte avertit avant
qu’un consommateur lent ne perde des entrées lors du nettoyage du stream.

### 3. Collecter les métriques

`GET /metrics` fournit le format texte Prometheus 0.0.4. Il ne demande pas
d’authentification. Les compteurs sont par processus, donc collectez les
métriques de chaque instance et laissez Prometheus faire l’agrégation.

Les métriques qui justifient une règle d’alerte :

| Métrique | Compte |
| --- | --- |
| `facet_event_loss_publish_flush_failures_total` | Échecs de vidage lors de la publication — des événements sont abandonnés. |
| `facet_event_loss_messages_dropped_total` | Messages de consommateurs abandonnés après des erreurs de gestionnaire. |
| `facet_event_lag_max` | Retard de groupe de consommateurs — monte avant qu’un groupe ne perde des entrées lors du nettoyage du stream. |
| `facet_consumer_consecutive_failures{name}` | Série d’échecs d’un consommateur de stream. |
| `facet_cron_task_failures_total{task}` | Exécutions de tâches cron ayant provoqué une exception. |
| `facet_db_replica_healthy{database}` | Fraîcheur de la réplique — `0` tant que le primaire sert de repli aux lectures. |
| `facet_db_ro_fallback{database}` | État du coupe-circuit de réplique — `1` tant que les lectures utilisent le pool de repli en lecture seule. |
| `facet_jobs_failed_total{kind}` | Lignes de tâches qui ont fini en `failed`. |
| `facet_fiber_restarts_total{fiber}` | Redémarrages de fibres supervisées. |
| `facet_http_requests_total{method,route,status_class}` | Requêtes HTTP, par classe de statut finale. |

Le registre émet 30 noms répertoriés au total. Lisez la liste complète
avec leurs types et significations dans
[Noms des champs de santé et des métriques](/fr/reference/health-metrics-names/).

Un relevé en direct de l’instance en marche :

```text
facet_consumer_consecutive_failures{name="cg:hooks:equipment"} 0
facet_consumer_consecutive_failures{name="cg:repl:rentals"} 0
facet_event_lag_max 0
facet_event_loss_messages_dropped_total 0
facet_event_loss_publish_events_dropped_total 0
facet_event_loss_publish_flush_failures_total 0
```

### 4. Activer le traçage

Configurez trois variables d’environnement avant le démarrage :

```sh
export OTEL_SERVICE_NAME=facet
export OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.internal:4318
export OTEL_RESOURCE_ATTRIBUTES=environment=production
```

Sans endpoint configuré, le processus construit des spans et les abandonne.
C’est le comportement par défaut sûr pour dev et test.

Chaque requête HTTP ouvre un span racine nommé `http.server.request`.
Chaque instruction SQL ouvre un span `db.query`, avec le texte SQL
tronqué à 2000 caractères. Un span qui finit en erreur porte un statut
d’erreur, si bien que les écritures en échec se retrouvent dans la
trace. Les défaillances de télémétrie ne font jamais échouer la requête
qu’elles observent.

### 5. Régler le format et le niveau des journaux

La section `logs:` optionnelle pilote tout le processus :

| Clé | Valeurs | Valeur par défaut |
| --- | --- | --- |
| `format` | `text`, `json` | `text` |
| `level` | `trace`, `debug`, `info`, `notice`, `warn`, `error`, `fatal` | `info` |

Une valeur inconnue fait échouer le démarrage. La variable
d’environnement `LOG_LEVEL` n’affecte pas le processus applicatif ; le
fichier est la seule source.

Au format `json`, un objet est écrit par ligne :

| Champ | Contenu |
| --- | --- |
| `ts` | Horodatage de l’entrée, RFC-3339 UTC. |
| `level` | Étiquette de sévérité, par exemple `INFO`. |
| `source` | Source du journal, par exemple `facet.jobs.manager`. |
| `message` | Le message de l’entrée. |
| `exception` | `{class, message}`, quand l’entrée en porte une. |
| `context` | Le contexte de journal local à la fibre, quand il est défini. |

:::tip
Les lignes de journal ne portent jamais d’identifiants. L’URL Redis
apparaît sous la forme `host:port/db`, jamais avec son mot de passe.
:::

## Exemple

Une configuration de production complète : journaux JSON en `info`,
traçage activé, et un contrôle de sonde après un déploiement.

```yaml
logs:
  format: json
  level: info
```

```sh
export OTEL_SERVICE_NAME=facet
export OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector.internal:4318
export OTEL_RESOURCE_ATTRIBUTES=environment=production

curl -sf http://127.0.0.1:3000/Healthcheck
```

## Dépannage

**`/Healthcheck` répond `503` avec `status: degraded`.**

Un consommateur de stream rapporte des échecs consécutifs, ou un pool
de base de données ou Redis est indisponible. Lisez `events.consumers`,
`database.pools` et `redis` dans le corps. L’état du consommateur est
rétabli automatiquement au prochain cycle normal.

**`/Healthcheck` indique un état sain, mais les événements ne réagissent pas.**

Le groupe de consommateurs a peut-être disparu, par exemple après une
perte de données Redis. La boucle journalise un WARN qui nomme le groupe
et le stream. Un redémarrage du backend recrée les groupes au démarrage.

**`/metrics` répond 404 par le nom d’hôte public.**

La passerelle ne le transmet pas. Collectez les métriques sur le port
backend du réseau privé, comme dans la commande sous **Avant de commencer**.

**Aucune trace n’arrive au collecteur.**

`OTEL_EXPORTER_OTLP_ENDPOINT` n’est pas configuré ou est injoignable. Sans
lui, le processus construit des spans et les abandonne. L’exportateur utilise
le protocole OTLP HTTP.

**Un changement de niveau ne fait rien.**

`LOG_LEVEL` ne pilote pas le processus applicatif. Posez `logs.level`
dans le fichier de configuration et redémarrez.

## Voir aussi

- [Noms des champs de santé et des métriques](/fr/reference/health-metrics-names/) — chaque nom de champ et de métrique, généré depuis la source.
- [Garanties de livraison d’événements](/fr/admin/under-the-hood/events-and-delivery/) — le contrat au-plus-une-fois que les compteurs de perte rendent visible.
- [Tâches de fond et cron](/fr/admin/keep-running/jobs-cron/) — les types de tâches derrière les métriques de tâches.
- [Exécuter avec des conteneurs](/fr/admin/install/containers/) — le contrôle de santé de l’image, qui interroge `/Healthcheck`.
- [Migrations de base de données](/fr/admin/keep-running/migrations/) — la séquence de démarrage que la sonde de disponibilité surveille.
- Documentation interne sur GitHub : [metrics.md](https://github.com/wearefacet/facet/blob/master/doc/backend/metrics.md), [telemetry.md](https://github.com/wearefacet/facet/blob/master/doc/backend/telemetry.md), [logging.md](https://github.com/wearefacet/facet/blob/master/doc/backend/logging.md), [event.md](https://github.com/wearefacet/facet/blob/master/doc/backend/event.md).
