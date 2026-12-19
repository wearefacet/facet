---
title: Opérateurs de filtre
description: Les opérateurs de filtre acceptés par chaque type de champ sur les routes de liste.
audience: [author, developer]
features: [DOC-02]
type: reference
sidebar:
  order: 4
verified_at: 008dd880
---

> Généré depuis `src/document/filter_compiler.cr` par `make gen-docs-filter-operators`. Ne modifiez pas ce fichier à la main.

Vous construisez une barre de filtres ou une requête API et vous devez connaître les opérateurs exacts acceptés par un type de champ. Les tableaux ci-dessous listent chaque opérateur par famille de types de champs, ainsi que les deux codes d’erreur renvoyés pour un filtre incorrect. La page [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) explique les filtres côté utilisateur.

Les routes de liste reçoivent les filtres comme paramètres de requête, par exemple `filters[status__eq]=active`. Une clé de filtre est un nom de champ avec un suffixe d’opérateur ; une clé sans suffixe correspond à `eq`. Chaque famille de types de champs a son tableau ci-dessous.

Un filtre incorrect renvoie l’un des deux codes suivants :

- `unsupported_filter_operator` — le champ n’accepte pas cet opérateur.
- `malformed_filter_value` — la valeur a une forme incorrecte.

Dans les deux cas, la réponse est `422`.

## Comparaison — la plupart des types de champs

Types concernés : any, color, data, date, datetime, dictionary, duration, enum, file, integer, longtext, object, phone, secret, string, url.
Les valeurs integer et duration sont comparées numériquement ; les autres types sont comparés comme du texte.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `between` | array | La valeur stockée est dans l’intervalle inclusif. La valeur est un tableau de deux éléments `[start, end]`. |
| `eq` | scalar | La valeur stockée est égale à la valeur donnée (égalité textuelle). |
| `gt` | scalar | La valeur stockée est strictement supérieure à la valeur donnée. |
| `gte` | scalar | La valeur stockée est supérieure ou égale à la valeur donnée. |
| `in` | array | La valeur stockée est égale à l’une des entrées du tableau, avec 100 entrées au maximum. |
| `lt` | scalar | La valeur stockée est strictement inférieure à la valeur donnée. |
| `lte` | scalar | La valeur stockée est inférieure ou égale à la valeur donnée. |
| `match` | scalar | La valeur stockée contient la sous-chaîne donnée, sans tenir compte de la casse. `%` et `_` sont interprétés littéralement. |
| `ne` | scalar | La valeur stockée n’est pas égale à la valeur donnée. |
| `starts_with` | scalar | La valeur stockée commence par le préfixe donné, sans tenir compte de la casse. |

## Champs de type array

Types concernés : array.
Ces opérateurs testent l’appartenance au tableau JSON stocké.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `contains` | scalar or array | Même correspondance que `eq` : le tableau stocké contient tous les éléments donnés. |
| `eq` | scalar or array | Le tableau stocké contient l’élément donné ou tous les éléments du tableau donné. |
| `overlaps` | scalar or array | Le tableau stocké partage au moins un élément avec le tableau donné. |

## Champs de type boolean

Types concernés : boolean.
Un booléen est un champ à deux états : seule l’égalité est disponible.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `eq` | scalar | La valeur est égale au booléen donné. |
| `ne` | scalar | La valeur n’est pas égale au booléen donné. |

## Champs de type money

Types concernés : money.
La valeur de comparaison est une chaîne de montant, précédée au besoin de la devise : `USD 12.50`. Un montant sans devise est comparé quelle que soit la devise.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `between` | array | Le montant est dans l’intervalle inclusif. La valeur est un tableau de deux éléments ; les deux bornes doivent porter la même devise. |
| `currency` | scalar | Le code de devise stocké est égal au code enregistré donné. |
| `eq` | scalar | Le montant est égal à la valeur donnée. |
| `gt` | scalar | Le montant est strictement supérieur à la valeur donnée. |
| `gte` | scalar | Le montant est supérieur ou égal à la valeur donnée. |
| `lt` | scalar | Le montant est strictement inférieur à la valeur donnée. |
| `lte` | scalar | Le montant est inférieur ou égal à la valeur donnée. |

## Champs de plage (dateperiod, period)

Types concernés : dateperiod, period.
La valeur stockée est un intervalle `{start, end}`.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `contains` | ISO-8601 string or array | L’intervalle stocké contient le point donné (une chaîne ISO-8601) ou l’intervalle `[start, end]` donné. |
| `eq` | array | L’intervalle stocké est égal à l’intervalle `[start, end]` donné. |
| `overlaps` | array | L’intervalle stocké et l’intervalle donné partagent au moins un point. |
| `within` | array | L’intervalle stocké se trouve dans l’intervalle `[start, end]` donné. |

## Champs de type reference

Types concernés : reference.
Une référence pointe vers un document cible ; chaque identifiant est accepté sous sa forme non qualifiée ou qualifiée.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `eq` | scalar | La référence pointe vers le document donné. L’identifiant non qualifié et la forme qualifiée `{domain}.{Doctype}.{id}` sont tous deux acceptés. |
| `in` | array | La référence pointe vers l’une des entrées du tableau, avec 100 entrées au maximum. Chaque entrée est acceptée sous sa forme non qualifiée ou qualifiée `{domain}.{Doctype}.{id}`. |
| `ne` | scalar | La référence ne pointe pas vers le document donné (mêmes deux formes). |

## La colonne système `id`

`id` est la colonne d’identifiant du document dans `projections` ; ce n’est pas un champ de doctype.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `between` | array | L’identifiant du document est dans l’intervalle inclusif. La valeur est un tableau de deux éléments. |
| `eq` | scalar | L’identifiant du document est égal à l’identifiant donné. |
| `gt` | scalar | L’identifiant du document se trie après l’identifiant donné. Les ULID se trient par date de création ; l’ordre est donc aussi chronologique. |
| `gte` | scalar | L’identifiant du document se trie après l’identifiant donné ou lui est égal. |
| `in` | array | L’identifiant du document est égal à l’une des entrées du tableau, avec 100 entrées au maximum. |
| `lt` | scalar | L’identifiant du document se trie avant l’identifiant donné. |
| `lte` | scalar | L’identifiant du document se trie avant l’identifiant donné ou lui est égal. |
| `match` | scalar | L’identifiant du document contient la sous-chaîne donnée, sans tenir compte de la casse. |
| `ne` | scalar | L’identifiant du document diffère de l’identifiant donné. |

## Colonnes système d’horodatage

Colonnes concernées : created_at, updated_at, deleted_at.
`deleted_at` filtre la liste de la corbeille (`include_deleted: true`) ; les lignes actives contiennent `NULL`.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `between` | array | La valeur de la colonne est dans l’intervalle inclusif. La valeur est un tableau de deux horodatages. |
| `eq` | scalar | La valeur de la colonne est égale à l’horodatage donné. La valeur est normalisée au format UTC RFC 3339 ; les décalages sont donc respectés. |
| `gt` | scalar | La valeur de la colonne est postérieure à l’horodatage donné. |
| `gte` | scalar | La valeur de la colonne est postérieure ou égale à l’horodatage donné. |
| `lt` | scalar | La valeur de la colonne est antérieure à l’horodatage donné. |
| `lte` | scalar | La valeur de la colonne est antérieure ou égale à l’horodatage donné. |
| `ne` | scalar | La valeur de la colonne diffère de l’horodatage donné. |

## Colonnes système d’acteur

Colonnes concernées : created_by, last_updated_by.
Chaque colonne reprend le `mutations.actioner_id` de la mutation correspondante : création ou dernière écriture (identifiant de compte brut, ou principal machine comme `system`). Une valeur `NULL` indique le système.

| Opérateur | Forme de la valeur | Signification |
|---|---|---|
| `eq` | scalar | L’identifiant d’acteur est égal à l’identifiant donné (identifiant de compte ou principal machine comme `system`). |
| `in` | array | L’identifiant d’acteur est égal à l’une des entrées du tableau, avec 100 entrées au maximum. |
| `match` | scalar | L’identifiant d’acteur contient le terme donné, sans tenir compte de la casse. |
| `ne` | scalar | L’identifiant d’acteur diffère de l’identifiant donné. |

## Recherche

`search` est un mot-clé de la grammaire, pas un champ.
Seule la clé sans suffixe est valide ; une forme suffixée (par exemple `search__match`) répond `422`.

| Clé | Forme de la valeur | Signification |
|---|---|---|
| `search` | scalar | Le texte de recherche du document contient le terme donné, sans tenir compte de la casse ni des accents. |

## Voir aussi

- [Périmètres nommés](/fr/build/model/access/named-scopes/)
- [Listes, filtres et vues enregistrées (tableau, kanban, calendrier)](/fr/use/finding/lists-and-views/)
- [Utiliser l’API REST](/fr/build/apps/data/rest-api/)
