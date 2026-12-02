---
title: Répartir les lectures sur une réplique
description: Ajoutez une réplique PostgreSQL dans le fichier de configuration et gardez chaque lecture cohérente avec la dernière écriture.
type: how-to
audience: [operator]
features: [PLT-18]
sidebar:
  order: 7
verified_at: 0d9d1df
---

Votre base primaire porte chaque lecture et chaque écriture, et les lectures
grandissent plus vite que les écritures. Facet peut envoyer les lectures vers
une réplique PostgreSQL et garder les clients justes : une lecture qui suit
une écriture attend que la réplique rattrape son retard, ou repart sur le
primaire. La fonction reste inactive tant que vous ne nommez pas une réplique
dans le fichier de configuration — aucun composant nouveau, aucune
modification de code.

## Quand l’utiliser

- La charge de lecture sature le primaire et les écritures semblent plus lentes.
- Vous voulez sortir les listes, les filtres et les rapports lourds de la base
  d’écriture.
- Vous exploitez déjà, ou prévoyez, la réplication en flux de PostgreSQL.

## Avant de commencer

- **Une standby PostgreSQL que Facet peut joindre.** Facet ne crée pas la
  réplique. Montez-la avec les outils PostgreSQL (`pg_basebackup` plus la
  réplication en flux est le chemin courant), gardez-la en récupération, et
  notez son URL de connexion.
- **Deux URL différentes.** La fonction ne s’active que lorsque l’URL de
  `replica:` diffère de l’URL de l’entrée. Un `replica:` qui pointe vers la
  même base reste inerte — Facet lit les deux valeurs et les compare au
  démarrage.
- **Un redémarrage.** Ces clés prennent effet au démarrage ; un rechargement
  ne les prend pas en compte.

## Étapes

### 1. Nommez la réplique dans le fichier de configuration

Ajoutez la sous-entrée `replica:` à une entrée `database.cluster`. Sur une
installation à une seule base, une entrée couvre tout avec la ressource `*` :

```yaml
database:
  statement_timeout_ms: 5000
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        replica:
          url: !env DATABASE_REPLICA_URL
        resources: ["*"]
```

Une installation qui utilise déjà la table de routage du cluster ajoute la
même sous-entrée `replica:` à l’entrée dont elle veut répartir les lectures.
La sous-entrée accepte les mêmes champs de dimensionnement que son parent —
réglez `replica.max_pool_size` quand les lectures dépassent les écritures.

### 2. Redémarrez et vérifiez les pools

Redémarrez le backend, puis interrogez la sonde de disponibilité :

```sh
curl -sf http://127.0.0.1:3000/Healthcheck
```

Le tableau `database.pools` porte maintenant deux entrées pour `main` — le
pool d’écriture (`rw`) et le pool de réplique (`ro`) :

```json
"pools": [
  { "database": "main", "role": "rw", "status": "ok", "error": null },
  { "database": "main", "role": "ro", "status": "ok", "error": null }
]
```

:::caution
La sonde vérifie le pool de réplique comme les autres. Une standby qui cesse
de répondre fait passer `/Healthcheck` en dégradé jusqu’à son retour, même si
Facet continue de servir les lectures depuis le primaire. Dimensionnez vos
alertes en conséquence.
:::

### 3. Réglez les trois clés (facultatif)

Les valeurs par défaut conviennent à la plupart des installations. Les trois
sont des clés de `database:`, et les trois doivent être positives — le
démarrage refuse zéro ou une valeur négative.

| Clé | Défaut | Rôle |
| --- | --- | --- |
| `database.replica_poll_interval_ms` | `5` | À quelle fréquence Facet demande à la réplique jusqu’où elle a rejoué. |
| `database.replica_max_wait_ms` | `100` | Combien de temps une lecture attend le rattrapage avant de repartir sur le primaire. |
| `database.replica_stale_after_ms` | `2000` | Combien de temps sans sondage réussi rend la réplique malsaine — chaque lecture part sur le primaire jusqu’à un sondage réussi. |

```yaml
database:
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
```

## Comment la cohérence est garantie

Une réplique garde toujours un petit retard sur le primaire. Facet referme
ce retard lecture par lecture, pour qu’un client ne lise jamais une position
plus ancienne que la dernière écriture qu’il a vue :

- **Les écritures distribuent une position.** Après chaque commit sur une
  entrée avec réplique, la réponse d’écriture porte la position de commit
  dans l’en-tête `X-Facet-LSN`. Les événements, les frames WebSocket et les
  livraisons webhook portent la même position.
- **Les lectures la rendent.** Un client renvoie la position la plus haute
  qu’il a vue dans `X-Facet-Min-LSN`. Facet sert cette lecture depuis la
  réplique seulement quand celle-ci a rejoué au moins jusque-là.
- **Jamais périmé, parfois plus lent.** Si la réplique est en retard, la
  lecture attend jusqu’à `replica_max_wait_ms`, puis s’exécute sur le
  primaire. Le pire cas est une lecture un peu plus lente — jamais des
  données anciennes.

<!-- d2
direction: down
read: "Read arrives with X-Facet-Min-LSN" {class: external}
caught: "Replica replayed that far?" {class: decision}
replica: "Read on the replica" {class: ok}
wait: "Wait for replay, up to the max wait"
primary: "Read on the primary" {class: info}

read -> caught
caught -> replica: "yes"
caught -> wait: "not yet"
wait -> replica: "caught up in time"
wait -> primary: "still behind"
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/f87f6130-light.svg" alt="Read arrives with X-Facet-Min-LSN" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/f87f6130-dark.svg" alt="Read arrives with X-Facet-Min-LSN" loading="lazy" />
</div>

Deux replis fonctionnent seuls, sans configuration :

- Une réplique qui cesse de répondre pendant `replica_stale_after_ms`
  envoie chaque lecture sur le primaire jusqu’à un nouveau sondage réussi.
- Un échec de réservation sur le pool de réplique marque la réplique
  malsaine et relance la lecture une fois sur le primaire. La requête
  n’échoue pas parce que la réplique est tombée.

## Qui renvoie la position

- **Le SDK TypeScript — rien à faire.** `@facetapp/sdk` enregistre chaque
  position qu’il voit et la renvoie à chaque requête. Voir
  [Le SDK TypeScript](/fr/build/apps/data/sdk/).
- **Les récepteurs webhook — un en-tête.** Une livraison porte la position
  de commit source dans `X-Facet-LSN`. Quand votre récepteur relit le
  document modifié, envoyez cette valeur dans `X-Facet-Min-LSN` sur la
  lecture. Voir [Contenu des webhooks](/fr/reference/webhook-payloads/).
- **Vos propres clients — deux en-têtes.** Capturez `X-Facet-LSN` dans les
  réponses d’écriture, gardez la plus haute, et envoyez-la dans
  `X-Facet-Min-LSN` sur les lectures suivantes. Une lecture sans cet
  en-tête part directement sur la réplique.

## Dépannage

**Les lectures n’atteignent jamais la réplique.**

Ouvrez `/metrics` et cherchez `facet_db_read_route_total`. Aucune série
signifie que le routage ne s’est jamais activé : l’URL de `replica:` égale
l’URL de l’entrée, ou l’entrée ne porte pas de `replica:`. Corrigez l’URL
et redémarrez.

**Les lectures retombent sans cesse — `facet_db_read_route_total{reason="timeout"}` grimpe.**

La réplique suit le primaire de plus de `replica_max_wait_ms`. Vérifiez le
retard de réplication côté PostgreSQL (`pg_last_wal_replay_lsn()` contre la
position du primaire). Réparez le lien de réplication, ou augmentez
l’attente maximale.

**Chaque lecture part sur le primaire — `facet_db_read_route_total{reason="unhealthy"}` grimpe.**

Le sondage échoue : la réplique est injoignable, ou les identifiants sont
faux. La jauge `facet_db_replica_healthy{database="main"}` vaut `0` tant
que le sondage échoue, et le journal porte un `WARN` de la source
`facet.db.replica` au plus toutes les dix secondes. Réparez la connexion ;
les lectures reviennent à la réplique au prochain sondage réussi.

**`/Healthcheck` signale le pool `ro` en erreur.**

La standby est tombée ou injoignable. Les lectures retombent sur le
primaire, l’application continue de fonctionner ; la sonde reste dégradée
tant que le pool ne répond plus. Remettez la standby en service.

## Exemple

Une section `database:` complète pour un primaire et une réplique, avec les
clés de réglage explicites :

```yaml
database:
  statement_timeout_ms: 5000
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        max_pool_size: 20
        replica:
          url: !env DATABASE_REPLICA_URL
          max_pool_size: 30
        resources: ["*"]
```

Les deux URL voyagent dans l’environnement. Après le redémarrage,
`/Healthcheck` liste les pools `rw` et `ro` pour `main`, et la première
réponse d’écriture porte un en-tête `X-Facet-LSN`.

## Voir aussi

- [Fichiers de configuration](/fr/admin/configure/configuration-files/) —
  comment le fichier se charge, et la table de routage du cluster qu’il peut
  porter.
- [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) — les
  sondes et les métriques que cette page nomme.
- [Performance et dimensionnement](/fr/admin/install/performance/) — ce
  qu’une instance délivre, et d’où viennent les limites.
- [Noms de santé et de métriques](/fr/reference/health-metrics-names/) —
  chaque nom de métrique, généré depuis la source.
- Les internes sur GitHub :
  [read-replica.md](https://github.com/wearefacet/facet/blob/main/doc/backend/read-replica.md) —
  la table de routage et le suivi de position en détail.
