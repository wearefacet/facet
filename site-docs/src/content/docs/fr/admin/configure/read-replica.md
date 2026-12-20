---
title: Répartir les lectures sur une réplique
description: Ajoutez une réplique PostgreSQL dans le fichier de configuration et gardez chaque lecture cohérente avec la dernière écriture.
type: how-to
audience: [operator]
features: [PLT-18]
sidebar:
  order: 7
verified_at: 86d0f869
---

Votre base primaire porte chaque lecture et chaque écriture, et les lectures
grandissent plus vite que les écritures. Facet peut envoyer les lectures vers
une réplique PostgreSQL et garantir des lectures cohérentes : une lecture qui
suit une écriture attend que la réplique rattrape son retard, ou repart sur le
primaire. La fonction reste inactive tant que vous ne nommez pas une réplique
dans le fichier de configuration — aucun composant nouveau, aucune
modification de code.

## Quand l’utiliser

- La charge de lecture sature le primaire et les écritures semblent plus lentes.
- Vous voulez sortir les listes, les filtres et les rapports lourds de la base
  d’écriture.
- Vous exploitez déjà, ou prévoyez, la réplication en flux de PostgreSQL.

## Avant de commencer

- **Une réplique PostgreSQL que Facet peut joindre.** Facet ne crée pas la
  réplique. Montez-la avec les outils PostgreSQL (`pg_basebackup` plus la
  réplication en flux est le chemin courant), gardez-la en récupération, et
  notez son URL de connexion.
- **Deux URL différentes.** La fonction ne s’active que lorsque l’URL de
  `replica:` diffère de l’URL de l’entrée. Un `replica:` qui pointe vers la
  même base reste inerte — Facet lit les deux valeurs et les compare au
  démarrage.
- **Un redémarrage.** Ces clés prennent effet au démarrage ; un rechargement
  ne les prend pas en compte.

## Étapes

### 1. Nommez la réplique dans le fichier de configuration

Ajoutez la sous-entrée `replica:` à une entrée `database.cluster`. Sur une
installation à une seule base, une entrée couvre tout avec la ressource `*` :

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

Redémarrez le backend, puis interrogez la sonde de disponibilité :

```sh
curl -sf http://127.0.0.1:3000/Healthcheck
```

Le tableau `database.pools` porte maintenant deux entrées pour `main` — le
pool d’écriture (`rw`) et le pool de réplique (`ro`) :

```json
"pools": [
  { "database": "main", "role": "rw", "status": "ok", "error": null },
  { "database": "main", "role": "ro", "status": "ok", "error": null }
]
```

:::caution
La sonde vérifie le pool de réplique comme les autres. Une réplique qui cesse
de répondre fait passer `/Healthcheck` en dégradé jusqu’à son retour, même si
le coupe-circuit garde chaque lecture fonctionnelle. Le tableau `replica`
dans le même corps montre l’état du coupe-circuit. Dimensionnez vos alertes
en conséquence.
:::

### 3. Réglage facultatif des clés

Les valeurs par défaut conviennent à la plupart des installations. Toutes
sont des clés de `database:`, et toutes doivent être positives — le
démarrage refuse zéro ou une valeur négative.

| Clé | Défaut | Rôle |
| --- | --- | --- |
| `database.replica_poll_interval_ms` | `5` | À quelle fréquence Facet demande à la réplique jusqu’où elle a rejoué tant qu’elle va bien. |
| `database.replica_max_wait_ms` | `100` | Combien de temps une lecture attend le rattrapage avant de repartir sur le primaire. |
| `database.replica_stale_after_ms` | `2000` | Combien de temps sans sondage réussi rend la réplique malsaine — chaque lecture part sur le primaire jusqu’à un sondage réussi. |
| `database.replica_trip_after` | `2` | Sondages échoués d’affilée qui déclenchent le coupe-circuit et retirent les lectures à la réplique. |
| `database.replica_recover_after` | `3` | Sondages réussis d’affilée, chacun avec un retard inférieur ou égal au plafond de reprise, qui rendent les lectures à la réplique. |
| `database.replica_trip_poll_interval_ms` | `10000` | À quelle fréquence Facet interroge la réplique quand le coupe-circuit est ouvert — un rythme lent pour une réplique déjà sortie. |
| `database.replica_trip_lag_bytes` | `30720000` | Le plafond de retard de déclenchement, en octets de WAL. Un retard supérieur pendant `replica_trip_lag_sustained_ms` déclenche le coupe-circuit. |
| `database.replica_recover_lag_bytes` | `10240000` | Le plafond de retard de reprise, en octets de WAL. Un sondage avec un retard inférieur ou égal compte vers la reprise. |
| `database.replica_trip_lag_sustained_ms` | `1000` | Combien de temps le retard doit rester au-dessus du plafond de déclenchement avant l’ouverture — un pic bref ne le déclenche pas. |
| `database.replica_trip_lag_ms` | — | Alias obsolète de `replica_trip_lag_bytes`, converti à 1024 octets par milliseconde. Définissez l’un des deux. |
| `database.replica_recover_lag_ms` | — | Alias obsolète de `replica_recover_lag_bytes`, converti à 1024 octets par milliseconde. Définissez l’un des deux. |

```yaml
database:
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
  replica_trip_after: 2
  replica_recover_after: 3
  replica_trip_lag_bytes: 30720000
  replica_recover_lag_bytes: 10240000
  replica_trip_lag_sustained_ms: 1000
```

## Comment la cohérence est garantie

Une réplique garde toujours un petit retard sur le primaire. Facet referme
ce retard lecture par lecture, pour qu’un client ne lise jamais une position
plus ancienne que la dernière écriture qu’il a vue :

- **Les écritures distribuent une position.** Après chaque commit sur une
  entrée avec réplique, la réponse d’écriture porte la position de commit
  dans l’en-tête `X-Facet-LSN`. Les événements, les frames WebSocket et les
  livraisons webhook portent la même position.
- **Les lectures la rendent.** Un client renvoie la position la plus haute
  qu’il a vue dans `X-Facet-Min-LSN`. Facet sert cette lecture depuis la
  réplique seulement quand celle-ci a rejoué au moins jusque-là.
- **Jamais de données périmées, parfois une lecture plus lente.** Si la
  réplique est en retard, la lecture attend jusqu’à `replica_max_wait_ms`,
  puis s’exécute sur le primaire. Le pire cas est une lecture un peu plus
  lente — jamais des données anciennes.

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

Deux mécanismes de repli fonctionnent automatiquement, sans configuration :

- Une réplique qui cesse de répondre pendant `replica_stale_after_ms`
  envoie chaque lecture sur le primaire jusqu’à un nouveau sondage réussi.
- Un échec de réservation sur le pool de réplique marque la réplique
  malsaine et relance la lecture une fois sur le primaire. La requête
  n’échoue pas parce que la réplique est tombée.

## Quand la réplique tombe

Une réplique morte ou en retard ne fait jamais échouer une lecture, et ne
sert jamais de lignes périmées. Un coupe-circuit surveille les sondages et
retire les lectures à la réplique jusqu’à ce qu’elle fasse ses preuves :

- **Déclenchement.** Après `replica_trip_after` sondages échoués d’affilée,
  un retard au-dessus de `replica_trip_lag_bytes` qui persiste pendant
  `replica_trip_lag_sustained_ms`, ou un échec de réservation sur le pool de
  réplique, le coupe-circuit s’ouvre. Un seul échantillon de retard élevé ne
  le déclenche pas. Un échec de réservation relance cette lecture sur le
  primaire aussitôt — aucune requête n’a encore tourné sur la réplique.
- **Pendant l’ouverture.** Les lectures tournent sur un petit pool en
  lecture seule que Facet ouvre à l’URL du primaire à la première lecture
  dégradée. Le primaire y applique la lecture seule, donc une lecture ne
  peut jamais écrire. Les sondages ralentissent à toutes les
  `replica_trip_poll_interval_ms`.
- **Reprise.** Après `replica_recover_after` bons sondages d’affilée,
  chacun avec un retard inférieur ou égal à `replica_recover_lag_bytes`, le
  coupe-circuit se referme et les lectures reviennent à la réplique. Un
  retard entre les deux plafonds remet à zéro la série de reprise sans
  déclencher le coupe-circuit.

Vous pouvez suivre l’état de deux façons :

```sh
curl -sf http://127.0.0.1:3000/Healthcheck | grep -o '"replica":.*'
```

Le tableau `replica` porte une entrée par réplique configurée :
`"ro_fallback": true` tant que le coupe-circuit est ouvert, un tableau vide
sans réplique configurée. Sur `/metrics`, la jauge
`facet_db_ro_fallback{database="main"}` vaut `1` avec la même signification.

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
signifie que le routage ne s’est jamais activé : l’URL de `replica:` égale
l’URL de l’entrée, ou l’entrée ne porte pas de `replica:`. Corrigez l’URL
et redémarrez.

**Les lectures retombent sans cesse — `facet_db_read_route_total{reason="timeout"}` grimpe.**

La réplique accuse plus de `replica_max_wait_ms` de retard sur le primaire.
Vérifiez le retard de réplication côté PostgreSQL
(`pg_last_wal_replay_lsn()` contre la position du primaire). Réparez le lien de
réplication, ou augmentez l’attente maximale.

**Chaque lecture part sur le primaire — `facet_db_read_route_total{reason="unhealthy"}` grimpe.**

Le sondage de position échoue, ou le coupe-circuit est ouvert : la réplique
est injoignable, les identifiants sont faux, ou le retard dépasse
`replica_recover_lag_bytes`. La jauge
`facet_db_replica_healthy{database="main"}` vaut `0` tant que le sondage
échoue, et le journal porte un `WARN` de la source `facet.db.replica` au
plus toutes les dix secondes. Réparez la connexion. Quand le coupe-circuit
est ouvert, les lectures reviennent à la réplique après
`replica_recover_after` sondages réussis d’affilée, chacun avec un retard
inférieur ou égal à `replica_recover_lag_bytes`.

**`facet_db_ro_fallback` vaut `1` longtemps.**

Le coupe-circuit est ouvert et les lectures tournent sur le pool de repli
en lecture seule. Vérifiez la réplique : elle est indisponible, ou son retard
de rejeu dépasse `replica_recover_lag_bytes`. Les lignes de journal
`replica_breaker_tripped` et `replica_breaker_recovered` de la source
`facet.db.replica` nomment la raison. Remettez la réplique en service ; la
jauge revient alors à `0`.

**`/Healthcheck` signale le pool `ro` en erreur.**

La réplique est arrêtée ou injoignable. Le coupe-circuit déplace les
lectures vers le pool de repli en lecture seule ; l’app continue de
fonctionner, mais la sonde reste dégradée jusqu’à ce que le pool réponde à
nouveau. Le tableau `replica` dans le même corps montre `"ro_fallback": true`
tant que le coupe-circuit est ouvert. Remettez la réplique en service.

## Exemple

Une section `database:` complète pour un primaire et une réplique, avec les
clés de réglage explicites :

```yaml
database:
  statement_timeout_ms: 5000
  replica_poll_interval_ms: 5
  replica_max_wait_ms: 100
  replica_stale_after_ms: 2000
  replica_trip_poll_interval_ms: 10000
  replica_trip_after: 2
  replica_recover_after: 3
  replica_trip_lag_bytes: 30720000
  replica_recover_lag_bytes: 10240000
  replica_trip_lag_sustained_ms: 1000
  cluster:
    databases:
      main:
        url: !env DATABASE_URL
        max_pool_size: 20
        replica:
          url: !env DATABASE_REPLICA_URL
          initial_pool_size: 0
          checkout_timeout_s: 2
          max_pool_size: 30
        resources: ["*"]
```

Le pool de réplique s’ouvre à la demande (`initial_pool_size: 0`) et porte
un `checkout_timeout_s` court. Un hôte tombé jette les paquets au lieu de
refuser la connexion ; sans cela, une connexion attendrait l’expiration du
système d’exploitation. Facet définit aussi le paramètre noyau
`TCP_USER_TIMEOUT` (2 s) sur chaque connexion de réplique, pour qu’une
connexion ouverte vers un hôte mort échoue vite.

Les deux URL sont lues dans l’environnement. Après le redémarrage,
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
- Les internes sur GitHub :
  [read-replica.md](https://github.com/wearefacet/facet/blob/master/doc/backend/read-replica.md) —
  la table de routage et le suivi de position en détail.
