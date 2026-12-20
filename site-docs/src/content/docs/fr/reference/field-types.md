---
title: Types de champs
description: Chaque type de champ, avec sa validation, sa normalisation et ses opérateurs de filtre.
audience: [author, developer]
features: [DOM-04, DOC-13]
type: reference
sidebar:
  order: 3
verified_at: 008dd880
---

> Généré depuis `src/doctype/field_types/` par `make gen-docs-field-types`. Ne modifiez pas ce fichier à la main.

Vous déclarez un champ de doctype et choisissez son type. Le type détermine comment une valeur est stockée, vérifiée et affichée. Le tableau liste chaque type avec sa validation, sa normalisation et les opérateurs de filtre disponibles sur les routes de liste. La page [Types de champs](/fr/build/model/data/field-types/) explique le concept ; cette page est la référence exhaustive.

Un champ de doctype déclare l’un des types ci-dessous. Le générateur lit le registre des types et le compilateur de filtres ; les textes de validation et de normalisation sont maintenus dans ses sources.

- **Normalisation** : elle s’exécute avant la validation à chaque création et mise à jour.
- **Opérateurs de filtre** : cette colonne liste les suffixes pris en charge par les routes de liste pour le type. La page [Opérateurs de filtre](/fr/reference/filter-operators/) donne la signification de chacun.

| Type | Validation | Normalisation | Opérateurs de filtre |
|---|---|---|---|
| `any` | Accepte toute valeur JSON. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `array` | Tableau JSON. Chaque élément non nul est validé selon le type `items` déclaré ; la définition doit déclarer `items`. | Applique la normalisation du type `items` à chaque élément non nul. | `contains`, `eq`, `overlaps` |
| `boolean` | Booléen JSON (`true` ou `false`). | Aucune. | `eq`, `ne` |
| `color` | Chaîne dans l’un des formats de couleur acceptés : `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, `rgb()`/`rgba()`, ou `hsl()`/`hsla()`. | Réécrit la valeur sous sa forme canonique `#RRGGBBAA` ; le canal alpha prend `FF` par défaut. Les valeurs non analysables restent inchangées afin que la validation les rejette. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `data` | La saisie client est toujours rejetée : le champ est calculé côté serveur (lecture seule). | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `date` | Chaîne au format `YYYY-MM-DD` représentant une date calendaire valide. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `dateperiod` | Objet avec `start` et `end` ; les deux bornes sont des dates ISO (`YYYY-MM-DD`) et `start` peut être égal à `end`. | Aucune. | `contains`, `eq`, `overlaps`, `within` |
| `datetime` | Chaîne représentant une date-heure ISO 8601 valide ; la saisie indique un décalage explicite (ou `Z`). | Convertit la valeur au format UTC RFC 3339 (`...Z`). | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `dictionary` | Objet dont les clés sont des chaînes. Chaque valeur non nulle est validée selon le type `values` déclaré ; la définition doit déclarer `values`. | Applique la normalisation du type `values` à chaque valeur non nulle. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `duration` | Entier positif ou nul (secondes). | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `enum` | Chaîne égale à l’une des clés `values` déclarées. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `file` | Chaîne contenant un ULID de 26 caractères (Crockford Base32), identifiant d’un artefact. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `integer` | Entier 64 bits respectant les bornes `min` et `max` déclarées. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `longtext` | Chaîne respectant les bornes de longueur `min` et `max` déclarées ainsi que `pattern` (mêmes règles que `string`). | Remplace `\r\n` et les `\r` isolés par `\n` avant la validation. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `money` | Objet avec une chaîne décimale `value` et un code `currency` enregistré dans le registre des devises. | Renseigne le membre `currency` avec la devise par défaut déclarée pour le champ lorsque le payload omet ce membre. | `between`, `currency`, `eq`, `gt`, `gte`, `lt`, `lte` |
| `object` | Objet. La validation utilise le sous-schéma `properties` déclaré : les clés inconnues sont rejetées et la présence des sous-champs requis est vérifiée. Si la définition ne déclare pas `properties`, l’objet accepte des clés quelconques. | Applique aux sous-valeurs correspondantes la normalisation de chaque type déclaré dans `properties`. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `period` | Objet avec `start` et `end` ; les deux bornes sont des date-heures ISO avec composante horaire et `start` est strictement antérieur à `end`. | Convertit les deux bornes au format UTC RFC 3339. | `contains`, `eq`, `overlaps`, `within` |
| `phone` | Chaîne non vide (volontairement souple : les formats de numéro varient selon les paramètres régionaux). | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `reference` | Identifiant de document qualifié `{domain}.{Doctype}.{id}` dont le préfixe correspond au doctype cible déclaré, ou forme URN `urn:facet:{domain}:{Doctype}:{id}`. `null` efface la valeur. Un champ de collection valide chaque élément. | Convertit la forme URN en forme pointée utilisée pour le stockage ; ajoute le doctype cible déclaré à un identifiant non qualifié. Chaque élément d’une collection est ensuite qualifié. | `eq`, `in`, `ne` |
| `secret` | Un jeton de préparation (`sh_` suivi d’un ULID de 26 caractères), un objet marqueur `{mode, version, set_at}` ou `null`. Le texte en clair n’est jamais accepté dans le contenu. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `string` | Chaîne respectant les bornes de longueur `min` et `max` déclarées ainsi que `pattern`. | Aucune. | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |
| `url` | URL `http(s)` absolue avec un nom d’hôte de type DNS ou un littéral IPv6 entre crochets. | Ajoute `https://` à un nom d’hôte contenant des points mais sans schéma (par exemple `www.acme.tld`). | `between`, `eq`, `gt`, `gte`, `in`, `lt`, `lte`, `match`, `ne`, `starts_with` |

## Voir aussi

- [Types de champs (guide)](/fr/build/model/data/field-types/)
- [Concevoir des doctypes](/fr/build/model/data/design-doctypes/)
- [Opérateurs de filtre](/fr/reference/filter-operators/)
