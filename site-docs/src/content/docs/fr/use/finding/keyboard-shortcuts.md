---
type: reference
title: Raccourcis clavier
description: Consultez les raccourcis de navigation, d’ouverture et d’enregistrement, ainsi que ceux de la palette, de l’assistant et du panneau d’aide.
audience: [user]
features: [FE-08]
sidebar:
  order: 3
verified_at: eee55a2
---

Vous pouvez utiliser l’espace de travail au clavier comme à la souris. Ces
tables listent chaque raccourci et son contexte. `Ctrl` correspond à `Ctrl`
sous Windows et Linux, et à `Cmd` sur Mac.

Hors d’un champ de texte, appuyez sur `?` pour afficher les raccourcis actifs.
Le panneau liste uniquement les raccourcis de la page active. Il est donc plus
court que cette référence.

## Partout dans l’espace de travail

| Raccourci | Action |
|---|---|
| `Ctrl+K` | Ouvrir ou fermer la palette de commandes |
| `Ctrl+I` | Ouvrir ou fermer l’assistant |
| `Ctrl+\` | Replier ou déplier la barre latérale |
| `?` | Afficher le panneau des raccourcis clavier |
| `Esc` | Réduire la fenêtre de l’assistant lorsque vous saisissez du texte dans cette fenêtre |

## Dans une liste

| Raccourci | Action |
|---|---|
| `C` | Créer un enregistrement de ce type |
| `j` ou `↓` | Surligner la ligne suivante |
| `k` ou `↑` | Surligner la ligne précédente |
| `Enter` | Ouvrir l’enregistrement surligné dans l’aperçu |
| `Enter` | Avec l’aperçu ouvert, ouvrir la page complète de l’enregistrement |
| `Esc` | Retirer le surlignage de la ligne |
| `/` | Atteindre le champ de recherche de la liste, si elle en possède un |

## Dans un enregistrement

| Raccourci | Action |
|---|---|
| `E` | Modifier l’enregistrement |
| `Ctrl+S` | Enregistrer le formulaire |
| `Ctrl+Enter` | Enregistrer le formulaire |

## Fonctionnement des raccourcis

Les raccourcis de lettres respectent les mêmes droits que les boutons : `C`
fonctionne uniquement si votre rôle permet de créer des enregistrements, et `E`
s’il permet de les modifier. Aucun raccourci ne donne plus de droits que les
boutons.

Les touches de lettres et `?` sont inactives pendant la saisie. Seules les
combinaisons avec `Ctrl` restent actives. Ainsi, `Ctrl+K` fonctionne depuis un
champ de recherche, mais pas `j`. Lorsqu’une boîte de dialogue est ouverte, elle
capture le clavier et les raccourcis de l’espace de travail sont désactivés.

Le navigateur conserve les combinaisons qu’il utilise déjà, comme `Ctrl+C` pour
copier et `Ctrl+T` pour ouvrir un onglet. Facet ne les intercepte pas.

## Dépannage

### Un raccourci de lettre ne fait rien

Le focus se trouve dans un champ de texte. Sortez d’abord du champ : les lettres
sont inactives pendant la saisie.

### Un raccourci ne fait rien quand une boîte de dialogue est ouverte

La boîte de dialogue capture le clavier. Fermez-la d’abord.

### `C` ou `E` ne fait rien

Votre rôle ne permet pas l’action demandée sur ce type d’enregistrement. Le
raccourci respecte les mêmes droits que les boutons : si le bouton est absent,
le raccourci ne fait rien. Demandez à votre administrateur ; voir
[Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

### Une combinaison du navigateur conserve son comportement

`Ctrl+C`, `Ctrl+T` et les combinaisons similaires appartiennent au navigateur ou
au système d’exploitation. Facet ne les utilise pas et ne les intercepte pas.

## Voir aussi

- [Recherche et palette de commandes](/fr/use/finding/search/) — fonction de
  `Ctrl+K`.
- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) —
  listes sur lesquelles ces raccourcis de ligne fonctionnent.
- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) —
  modification avec `E` et enregistrement avec `Ctrl+S`.
- [Interroger l’assistant](/fr/use/assistant/) — fenêtre ouverte par `Ctrl+I`.
