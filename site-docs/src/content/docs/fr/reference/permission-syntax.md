---
type: reference
title: Syntaxe des lignes de permission
description: La grammaire des lignes de permission, avec des exemples et leurs effets.
audience: [admin, developer]
features: [RBC-01, RBC-03, RBC-06]
sidebar:
  order: 15
verified_at: 35d690ca
---

Vous rédigez un rôle et devez savoir exactement ce que chaque ligne de
permission attribue. Une ligne de permission est un objet JSON dans le tableau
`permissions` d’un document `iam.Roles`. Elle attribue une action sur un chemin
de doctype, avec un périmètre de lignes facultatif et une soustraction de
chemins facultative.

Cette page donne la grammaire exacte que l’analyseur accepte et l’effet de
chaque forme.

## Structure d’une ligne

Une ligne porte quatre parties. `action` et `on` sont obligatoires ;
`scope` et `except` sont facultatifs.

```json
{ "action": "<action>", "on": "<domain>.<path>", "scope": ["$<alias>"], "except": ["<domain>.<Doctype>"] }
```

| Partie | Obligatoire | Forme |
| --- | --- | --- |
| `action` | oui | `read`, `create`, `update`, `delete`, `*` (toutes les actions), ou une action nommée comme `activate` ou `publish_artifact`. La correspondance est exacte ; seul `*` est un joker. `write` est un alias réservé aux grants d’app — un grant d’app le développe en `create` + `update`, et le validateur de rôles le refuse sur une ligne de permission avec le motif « not a role action ». |
| `on` | oui | Un chemin séparé par des points : le domaine, puis les segments de doctype. Les noms de domaine sont en minuscules avec des tirets ; les segments de doctype sont en CamelCase. |
| `scope` | non | Un tableau de chaînes `$<alias>`. Chaque alias nomme un périmètre déclaré sur le doctype feuille. Les alias se combinent en OU. |
| `except` | non | Un tableau de chemins concrets `domain.Doctype`. Chaque entrée retire son sous-arbre de la ligne. |

L’analyseur normalise chaque ligne vers cette forme. Trois règles valent pour
toutes les formes :

- Un `scope` absent vaut toutes les lignes.
- Un `$all` dans un tableau `scope` réduit la ligne à un accès sans
  restriction.
- Une entrée `except` n’attribue jamais rien. Elle réduit seulement la ligne
  qui la porte.

## Le chemin `on`

| Forme | Correspond à |
| --- | --- |
| `crm.Deal` | Le doctype `crm.Deal`. |
| `crm` | Tous les doctypes du domaine `crm`, doctypes enfants inclus. |
| `crm.Deal.Comment` | Le sidecar `Comment` attaché à `Deal`, via le chemin imbriqué de l’hôte. Une ligne sur `crm.Deal` le couvre par préfixe. |
| `crm.Project` | `crm.Project`, plus ses sidecars par préfixe. Un enfant de composition (`member_of`) n’est pas couvert — il faut sa propre ligne. |
| `*.*` | Tous les doctypes de tous les domaines. La seule forme joker. |

Une ligne `read on core.Comment` sert la route plate `/Api/core/Comment`,
mais pas une route imbriquée sous un hôte. La route imbriquée utilise le
chemin de l’hôte et le nom du sidecar.

Le contrôle vérifie un enfant de composition (`member_of`) niveau par niveau,
sauf pour les exceptions de métadonnées ci-dessous. L’enfant et chaque
ancêtre doivent avoir une ligne pour ce niveau. Il faut donc `read on crm.Order`
et `read on crm.Line` ensemble. Une ligne parente seule répond `403`. Une ligne
de chemin complet (`crm.Order.Line`) ne remplace pas ces lignes par niveau.
Une ligne `read on hr` ou `*.*` couvre chaque niveau.

Les enfants `core.CollectionView` et `core.DocumentView` de `core.DocType`,
ainsi que `core.DocType` et `core.Domain`, suivent le garde-fou des
métadonnées : ils n’exigent ni ligne sur un ancêtre ni périmètre de chaîne
parente.

Règles que le validateur impose :

- Le segment de domaine doit correspondre à `[a-z][a-z0-9-]*`. Les segments de
  chemin doivent correspondre à `[A-Z][a-zA-Z0-9]*` (CamelCase).
- Le domaine joker `*` n’est valide qu’avec le doctype joker : le chemin
  complet doit être `*.*`. Une forme mixte comme `*.Deal` est une erreur.
- Une ligne `*.*` est une ligne joker. Le garde-fou d’autorité des rôles
  n’autorise que l’appelant dont le propre rôle atteint `*.*` à l’écrire.
- Chaque ligne qu’un appelant écrit doit être couverte par les lignes de son
  propre rôle ou par l’état antérieur du rôle qu’il modifie. Le garde-fou
  d’autorité des rôles refuse une écriture de rôle qui accorde des pouvoirs
  que l’appelant ne détient pas (un élargissement).

## Le champ `scope`

L’analyseur accepte les deux formes et les normalise en tableau : une chaîne
unique devient un tableau à une entrée, et `"$all"` réduit tout le résultat à
un accès sans restriction. La forme tableau est la forme canonique — envoyez
toujours celle-ci. La forme à chaîne unique est une forme ancienne que des
rôles stockés peuvent encore porter ; l’analyseur la normalise toujours, si
bien qu’aucun chemin d’écriture ne la refuse (écart #12).

| Forme | Lignes couvertes |
| --- | --- |
| absent | Toutes les lignes. |
| `"$all"` | Toutes les lignes. Équivalent à l’absence. |
| `["$mine"]` | Les lignes qui correspondent au périmètre `mine` déclaré sur le doctype feuille. |
| `["$mine", "$global"]` | Les lignes qui correspondent à `mine` **ou** `global` — les alias se combinent en OU. |
| `["$all", "$mine"]` | Toutes les lignes. N’importe quelle entrée `$all` réduit tout le tableau. |

Chaque alias doit être déclaré dans le bloc `scopes:` du doctype feuille. Le
validateur rejette un alias inconnu à l’écriture du rôle ; le contrôle le
développe par rapport à la définition active au moment de la requête. Le rôle
ne définit jamais lui-même le prédicat de requête. Une ligne qui associe `create`
à un périmètre reste légale — le validateur avertit, car le périmètre ne peut
pas contrôler une création (aucune ligne à vérifier). Le périmètre est un
canal d’intention qu’un hook Lua de création lit via `ctx.actor.scope`. Voir
[Périmètres de lignes](/fr/admin/people/row-scopes/) pour la grammaire de
déclaration.

## Le champ `except`

| Règle | Détail |
| --- | --- |
| Forme d’entrée | Un chemin concret `domain.Doctype`. Au moins deux segments ; aucun `*` nulle part. |
| Correspondance | Une entrée fait une correspondance par préfixe comme `on` : une entrée sur `core.DocType` exclut aussi `core.DocType.Comment`. |
| Effet | Une cible qui correspond à l’une des entrées ne correspond jamais à la ligne, même quand elle correspond à `on`. |
| Validation | Les entrées sont vérifiées à l’analyse. Une entrée mal formée fait échouer l’écriture du rôle. |

`except` soustrait des chemins à une ligne. Ce n’est pas un système de refus.
Il permet à un nouveau grant avec périmètre de s’appliquer sur les mêmes
chemins, à côté d’une ligne générale.

## Exemples et effets

| Ligne de permission | Effet |
| --- | --- |
| `{"action": "read", "on": "production.Project"}` | Lire toutes les lignes de `production.Project`. Un enfant `member_of` nécessite sa propre ligne. |
| `{"action": "read", "on": "production.Project", "scope": ["$mine"]}` | Lire uniquement les lignes qui correspondent au périmètre `mine`. Une liste ne montre que ces lignes. La lecture d’une autre ligne répond `404`. |
| `{"action": "read", "on": "production.Project", "scope": ["$mine", "$global"]}` | Lire les lignes que l’appelant possède, plus les lignes sans propriétaire. |
| `{"action": "read", "on": "production.Project", "scope": "$all"}` | Lire toutes les lignes — la forme explicite d’un périmètre omis. Forme chaîne ancienne ; utilisez la forme tableau dans les écritures. |
| `{"action": "read", "on": "hr"}` | Lire tous les doctypes du domaine `hr`. |
| `{"action": "update", "on": "*.*", "except": ["core.Domain", "core.DocType"]}` | Mettre à jour tous les documents sauf les deux surfaces de définition et leurs enfants imbriqués. |
| `{"action": "*", "on": "*.*"}` | Toutes les actions sur tous les doctypes. Le rôle `admin` créé par l’initialisation porte cette ligne. |
| `{"action": "activate", "on": "core.DomainGrant"}` | Exécuter l’action nommée `activate` sur `core.DomainGrant`. Lectures, créations, mises à jour et suppressions restent non attribuées. |
| `{"action": "create", "on": "crm.Deal", "scope": ["$mine"]}` | Créer une affaire. Le périmètre n’est **pas** appliqué à la création — aucune ligne n’existe encore à vérifier. C’est un canal d’intention qu’un hook Lua de création lit via `ctx.actor.scope`. Le contrôle de domaine émet un avertissement pour de telles lignes. |

Les réponses du contrôle diffèrent selon la classe de refus :

- Aucune ligne de permission ne correspond à la fois à l’action et au doctype
  → `403` sur la surface contrôlée.
- Une permission correspond, mais la ligne visée ne satisfait pas son périmètre
  (opérations sur un seul document) → le `404` sans divulgation.
- Une requête de liste → le périmètre se compile dans la requête. La liste
  reste réduite au périmètre, éventuellement vide. Une liste filtrée par
  périmètre ne devient jamais un `403`.

## Exemple complet

Un rôle pour une équipe de support. `helpdesk.Ticket` est la racine de
l’agrégat et `helpdesk.TicketReply` son enfant de composition
(`member_of: Ticket`). `Ticket` déclare le périmètre nommé `unresolved` ;
`TicketReply` déclare `mine`.

```json
{
  "name": "support_agent",
  "level": 20,
  "visible_tags": {"*.*": ["default"]},
  "permissions": [
    { "action": "read",   "on": "helpdesk.Ticket" },
    { "action": "read",   "on": "helpdesk.TicketReply" },
    { "action": "create", "on": "helpdesk.Ticket" },
    { "action": "update", "on": "helpdesk.Ticket", "scope": ["$unresolved"] },
    { "action": "delete", "on": "helpdesk.TicketReply", "scope": ["$mine"] }
  ]
}
```

Le porteur de ce rôle peut :

- Lire tous les tickets et toutes les réponses — le rôle possède une ligne
  `read` par niveau, et Facet vérifie les deux.
- Créer des tickets. La création est sans restriction.
- Mettre à jour un ticket tant que sa ligne correspond au périmètre
  `unresolved`, par exemple un ticket dont `status` n’est pas `closed`. Une
  mise à jour d’un ticket fermé répond `404`.
- Supprimer ses propres réponses — les lignes que le porteur a rédigées — sous
  un ticket qu’il peut lire.

  Le même porteur ne peut pas :

- Supprimer des tickets — aucune ligne `delete` n’atteint `helpdesk.Ticket`,
  et une suppression ne passe jamais par la ligne `update`.
- Lire ou écrire des réponses sans la ligne `helpdesk.TicketReply` : la route
  imbriquée et la liste non imbriquée des réponses répondent `403`.
- Supprimer la réponse d’un autre agent — le périmètre `mine` ne correspond
  pas, la réponse est `404`.
- Mettre à jour un ticket fermé — le périmètre `unresolved` ne correspond pas.
- Lire ou écrire quoi que ce soit hors de `helpdesk.Ticket` et de
  `helpdesk.TicketReply` — tout autre doctype répond `403`.
- Voir les champs étiquetés au-delà de `default` — la carte `visible_tags`
  n’accorde que l’étiquette `default`, sur chaque doctype.

## Visibilité des champs

La visibilité des champs ne fait pas partie d’une ligne de permission. Le rôle
porte une carte `visible_tags` indexée par chemin de doctype ; chaque champ
porte `tags`. Facet fait l’union des étiquettes de chaque entrée qui correspond
au doctype lu — `*.*` correspond toujours, et une clé `domain.*` ou
`domain.Doctype` élargit le grant. Un champ est visible quand toutes ses
étiquettes figurent dans cette union. Une carte absente ou vide vaut par
défaut `{"*.*": ["default"]}` ; l’étiquette joker `*` rend tous les champs
visibles. Une écriture dans un champ invisible reçoit une réponse `403`. Voir
[Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/).

## Voir aussi

- [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/) — modifier les documents de rôle.
- [Périmètres de lignes](/fr/admin/people/row-scopes/) — déclarer et référencer les périmètres.
- [Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/) — le masque champ par champ.
