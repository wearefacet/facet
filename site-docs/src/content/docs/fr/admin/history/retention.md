---
title: "Rétention : ce qui est gardé"
description: Ce que Facet garde, pour combien de temps, et où vous réglez chaque fenêtre.
type: how-to
audience: [admin, operator]
features: [AUD-05, AUD-06, AUD-07]
verified_at: eee55a2
sidebar:
  order: 2
---

Avant la revue de protection des données de Brightwater, Ravi doit répondre
à une question en mots simples : que garde Facet, et pour combien de
temps ? La réponse courte : l’historique complet de chaque document est
conservé pendant 180 jours par défaut. Les changements plus anciens se
replient en un instantané par document ; la profondeur du retour arrière
est donc limitée à 180 jours. Les autres classes de données ont leurs
propres règles de conservation. Les sections ci-dessous listent chaque classe,
puis montrent où vous réglez les fenêtres.

## Quand l’utiliser

- Vous rédigez la politique de rétention des données de votre organisation.
- Vous réglez les fenêtres d’un déploiement.
- Vous indiquez jusqu’à quelle profondeur un retour arrière peut aller.

## Ce que Facet garde

PostgreSQL conserve l’état durable. Redis conserve l’état à courte durée de
vie. Chaque classe ci-dessous nomme sa fenêtre et l’endroit où elle se règle.

| Classe de données | Ce qui est gardé | Pendant combien de temps |
| --- | --- | --- |
| Documents | L’état courant de chaque document actif. | Tant que le document est actif. Un `delete` crée un tombstone ; la ligne n’est pas supprimée. |
| Historique | Le journal complet des changements de chaque document. | `mutations.retention_days`, 180 par défaut. `0` conserve tout. Les lignes plus anciennes se replient en une ligne d’instantané par document. |
| Mises à jour fusionnées | Les mises à jour dans `mutations.coalesce_window_minutes` (3 par défaut) sont fusionnées en une ligne lorsque toutes les conditions ci-dessous sont remplies. | La ligne fusionnée remplace l’ancienne. L’ancien id répond `404` dans la fenêtre. |
| Tombstones | Un document supprimé conserve son contenu, ses liens et son texte de recherche. Le libellé et les métadonnées restent. | La purge efface le payload après `tombstone.content_retention_days`, 30 par défaut. `0` le conserve indéfiniment. |
| Événements | Chaque flux Redis conserve les événements récents pour les réactions. | Élagage temporel selon `event.retention_seconds` (600 secondes par défaut), sans supprimer les entrées non lues par un groupe ; `0` désactive cet élagage. `event.maxlen` (1 000 000 entrées par shard par défaut) reste la limite de rafale. La livraison est au plus une fois ; PostgreSQL conserve l’état durable. |
| Jobs et appels webhook | Les lignes des jobs d’arrière-plan terminés et des appels webhook. | `jobs.retention_days`, 30 par défaut. |
| Sessions et tokens | Sessions de refresh, tokens d’accès, défis MFA, liens de gestion des identifiants. | Session de refresh : 14 jours. Token d’accès : 15 minutes. Défi MFA : 5 minutes. Liens de gestion des identifiants : 24 heures. La déconnexion efface la session. |
| Fichiers | Les octets téléversés et leurs métadonnées. | Conservés tant qu’un document actif les possède. Les fichiers sans propriétaire sont purgés après `artifact.prune_after_days`, 30 par défaut, quand aucune référence récente ne les nomme. `0` conserve tout. |
| Événements de connexion | Les documents `iam.LoginEvent` enregistrent les connexions, les verrouillages, les changements de sécurité, et les refus d’app ou SSO. | Ils suivent les fenêtres de document et d’historique ci-dessus. |

Notes par classe :

**Historique.** La passe de compactage, quotidienne par défaut à 03:45,
remplace chaque changement plus ancien que la fenêtre par une ligne
d’instantané synthétique par document. La ligne d’instantané conserve
l’horodatage d’origine et maintient l’ordre des lignes contigu. Le document
lui-même ne change jamais, et aucun événement n’est émis. Un document
supprimé conserve toujours sa ligne `delete` finale et la ligne qui la
précède, si bien qu’une restauration reste possible. Une table de
surcharges par doctype peut raccourcir la fenêtre pour certains doctypes.

**Fusion à l’écriture.** Facet fusionne deux `update` en une ligne lorsque
toutes ces conditions sont remplies : la ligne précédente est la dernière
mutation du document et une `update` dans la fenêtre ; son cluster causal ne
contient aucune autre ligne ; les deux écritures ont le même acteur, le même
canal et les mêmes `app`, `api_key` et `acting_role` ; et les deux écritures
sont des requêtes racines non pilotées. Une écriture pilotée — mise à jour
d’une action, appel `document.*` imbriqué, appel d’outil de l’assistant ou
recalcul de réplication — ne fusionne jamais et ne peut pas absorber une
écriture ultérieure. La ligne porte un nouvel id et un changement composé.
L’historique présente un petit trou dans l’ordre des lignes à l’endroit où
des lignes ont été fusionnées. Un retour arrière vers la ligne fusionnée
restaure l’état final.

**Tombstones.** Le payload conservé permet à Facet de vérifier les
périmètres de lignes pour les événements `delete`. Le payload n’apparaît
jamais dans les listes, les résultats de recherche ou les instantanés :
chaque filtre de liste cible uniquement les lignes actives. Le libellé
reste, si bien que les vues d’audit peuvent nommer un document supprimé.

**Événements.** Facet traite la livraison des événements comme au plus une
fois, par conception. Un événement perdu est une réaction perdue, et
presque chaque réaction a un mécanisme de rattrapage. L’élagage temporel
conserve les entrées non lues. Un groupe à `0-0` avec un retard positif ou
inconnu bloque la troncature à `0-0` ; `XTRIM MINID 0-0` ne supprime aucune
entrée. L’avertissement utilise l’âge de la plus ancienne entrée et reste
silencieux dans la fenêtre de rétention. Un groupe `0-0` vide et à jour ne
bloque pas la troncature. `event.maxlen` plafonne les rafales. La vérification
de retard avertit avant qu’un consommateur lent n’atteigne l’une des limites,
tant que des entrées attendent d’être lues. Le réconciliateur conserve les
groupes sans consommateur ; un opérateur supprime un tel groupe manuellement,
seulement après confirmation de son propriétaire. Le réconciliateur de webhooks
rejoue les mises en file de webhooks manquées depuis l’historique, à
l’intérieur de `webhook.reconcile_window_hours`, 24 par défaut. Cette
fenêtre doit rester en dessous de `jobs.retention_days`.

**Sessions.** Les durées de vie viennent des clés de configuration
`iam.jwt.refresh_token_ttl` (1 209 600 secondes) et
`iam.jwt.access_token_ttl` (900 secondes). Les liens de réinitialisation du
mot de passe, d’invitation et de première création d’identifiants ont une
durée définie par `iam.change_password_expiration` (86 400 secondes). Le
défi MFA dure 5 minutes. Une perte complète de Redis force chacun à se
reconnecter et peut aussi entraîner la perte d’événements et de leurs
réactions. PostgreSQL conserve l’état durable.

**Fichiers.** Un fichier possédé par un document actif est conservé. Les
lignes propriétaires ne disparaissent qu’avec leur document, leur domaine
ou le fichier lui-même. Un fichier sans propriétaire actif est purgé après
la fenêtre, sauf si une référence dans la fenêtre le nomme encore.

:::caution[La fenêtre d’historique borne la profondeur du retour arrière]
Une cible de retour arrière plus ancienne que la fenêtre répond `404`.
Élargir la fenêtre ne ramène pas les lignes compactées — voir
[Revenir en arrière](/fr/admin/history/roll-back/).
:::

## Régler les fenêtres

Il vous faut l’accès au fichier de configuration du serveur, ou
l’interface admin avec des droits sur les paramètres de la plateforme.

1. Modifiez `config.<environment>.yml`. Le fichier est la source de vérité
   pour chaque fenêtre. L’exemple ci-dessous montre les clés de rétention
   avec leurs défauts.
2. Pour changer une fenêtre sans redémarrer, surchargez-la à l’exécution.
   Ouvrez **Configurer → Plateforme → Paramètres** et réglez
   `mutations.retention_days` ou `tombstone.content_retention_days`. Une
   surcharge s’applique à partir de la prochaine passe planifiée. Une
   surcharge de `0` signifie une conservation indéfinie.
3. Les surcharges par doctype sont définies uniquement dans le fichier. La
   page des paramètres ne permet pas de les modifier.

:::tip
La page des paramètres marque chaque valeur surchargée avec un badge
« surcharge ». Cliquez sur **Rétablir le fichier** pour retirer la
surcharge et suivre de nouveau le fichier.
:::

### Exemple

```yaml
# Clés de rétention avec leurs défauts.
mutations:
  retention_days: 180
  retention_overrides:
    "core.SchematicLayout": 7
  compaction_cron: "45 3 * * *"
  coalesce_window_minutes: 3

tombstone:
  content_retention_days: 30
  prune_cron: "15 4 * * *"

event:
  retention_seconds: 600
  maxlen: 1000000

jobs:
  retention_days: 30

artifact:
  prune_after_days: 30
```

## Dépannage

### Le journal des mutations continue de grossir

La fenêtre est `0`, ce qui désactive la passe. Vérifiez la valeur effective
sur la page des paramètres.

### Un retour arrière répond `404` et nomme une fenêtre

La cible est plus ancienne que la fenêtre — voir
[Revenir en arrière](/fr/admin/history/roll-back/).

### L’historique montre un trou dans l’ordre des lignes

Des mises à jour du même acteur ont été fusionnées à l’écriture. La ligne
la plus récente porte le changement composé.

## Voir aussi

- [Revenir en arrière](/fr/admin/history/roll-back/) — la limite que crée
  la fenêtre.
- [Voir qui a fait quoi](/fr/admin/history/audit/) — lire le journal que la
  fenêtre borne.
- [Le journal des mutations, en détail](/fr/admin/under-the-hood/change-log/) et
  [Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/) —
  les concepts.
- [Passer en production](/fr/admin/install/production/) — où se trouve le
  fichier de configuration.
- Internes sur GitHub :
  [mutation.md](https://github.com/wearefacet/facet/blob/master/doc/backend/mutation.md),
  [event.md](https://github.com/wearefacet/facet/blob/master/doc/backend/event.md).
- [Sécurité et gouvernance](/fr/discover/security/)
