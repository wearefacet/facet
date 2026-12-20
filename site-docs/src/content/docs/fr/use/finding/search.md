---
type: how-to
title: Recherche et palette de commandes
description: Ouvrez une page ou un enregistrement avec la palette de commandes et recherchez dans un domaine ou dans tous ceux que vous pouvez lire.
audience: [user]
features: [FE-07, DOC-06]
sidebar:
  order: 2
verified_at: eee55a2
---

Vous connaissez une partie du nom — client, tente ou réservation — et vous voulez
ouvrir l’enregistrement directement. La **palette de commandes** ouvre des pages,
trouve des enregistrements et exécute des commandes depuis une seule zone.
Appuyez sur `Ctrl+K` et saisissez votre recherche.

## Avant de commencer

- [Visite de l’espace de travail](/fr/use/first-day/) — présentation de l’espace
  de travail et de ses principales zones.

![Champ de recherche dans la barre supérieure : le raccourci Ctrl+K ouvre cette même zone.](/screens/use/finding-search-1.png)

## La palette de commandes

Appuyez sur `Ctrl+K` (`Cmd+K` sur Mac) ou sélectionnez le champ de recherche dans
la barre supérieure. La palette s’ouvre avec au plus quatre groupes :

| Groupe | Ce qu’il contient |
|---|---|
| **Naviguer** | Domaines et types d’enregistrement ; sélectionnez une entrée pour ouvrir sa liste |
| **Récents** | Les enregistrements que vous avez ouverts récemment dans ce domaine |
| **Enregistrements** | Les enregistrements qui correspondent à votre saisie |
| **Actions** | Des commandes, comme ouvrir l’assistant ou replier la barre latérale |

Les groupes vides restent masqués. Utilisez `↑` et `↓` pour vous déplacer,
`Enter` pour exécuter et `Esc` pour fermer. `Ctrl+K` ferme aussi la palette.

Dans **Configurer**, la palette affiche les pages de configuration et un lien vers
l’espace de travail. **Builder** ne montre pas de champ de recherche dans la barre
supérieure, mais `Ctrl+K` y ouvre la palette.

## Rechercher des enregistrements

Saisissez au moins deux caractères. Le groupe **Enregistrements** regroupe les
résultats par type d’enregistrement et les classe du plus proche au moins proche :

- La recherche accepte une partie de mot : `vire` trouve *Château de Vireloup*.
- La casse et les accents sont ignorés : `chateau` trouve le même enregistrement.
- Les résultats montrent des noms d’enregistrements, pas des valeurs de champs.
- La recherche renvoie au plus 25 enregistrements, dont au plus 5 d’un même type.
  Avec un terme trop courant, saisissez un mot plus long pour réduire les
  résultats.

Certains enregistrements ont un enregistrement parent : une ligne de réservation
dans une réservation, un contact dans une société. Si la correspondance porte sur
l’enregistrement enfant, le nom du parent s’affiche avec cet enregistrement en
dessous. Sélectionnez le résultat pour ouvrir l’enregistrement parent.

## Étendre la recherche à tous les domaines

La recherche porte d’abord sur le domaine actif. Pour l’étendre, sélectionnez
**Rechercher « … » dans tous les domaines** au bas des résultats. Une pastille
**Tous les domaines** indique alors le périmètre étendu. Sélectionnez-la pour
revenir au domaine actif.

Cette option reste disponible même sans résultat dans le domaine actif. Elle
permet d’atteindre un enregistrement dans un autre domaine.

## Exécuter une commande

Le groupe **Actions** reprend les pages et commandes de la barre latérale, selon
les droits de votre rôle. Les commandes non autorisées restent masquées.
Sélectionnez-en une pour l’exécuter.

## Ce que la recherche trouve — et ce qu’elle ignore

La recherche lit les noms des enregistrements et le texte de recherche que
l’auteur du domaine a défini pour chaque type. Ce texte contient le nom et les
champs clés. Pour les commentaires, il contient aussi le texte du commentaire.
La recherche porte sur ce texte, et non sur chaque champ séparément.

La recherche ne trouve **pas** :

- Les fichiers et leur contenu — les pièces jointes restent hors de la recherche.
- Les enregistrements que votre rôle ne peut pas lire. La recherche suit les
  mêmes règles que vos listes : ce que vous ne pouvez pas ouvrir n’apparaît pas.
  Voir [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).
- Les enregistrements supprimés, même ceux qui se trouvent dans la corbeille.

Le champ de recherche d’une page de liste remplit une autre fonction : il filtre
uniquement la liste active. Voir
[Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/).

## Dépannage

### La recherche ne renvoie aucun enregistrement

Vérifiez les points suivants :

1. Saisissez au moins deux caractères.
2. Essayez une partie plus longue du nom. Un terme court peut atteindre la limite
   de 25 enregistrements avant l’affichage de celui recherché.
3. Vérifiez le périmètre. L’enregistrement peut se trouver dans un autre domaine ;
   sélectionnez **Rechercher « … » dans tous les domaines**.
4. Vérifiez le type d’enregistrement. Si son auteur n’a défini aucun texte de
   recherche, il n’apparaît jamais ici.
5. Toujours rien ? L’enregistrement peut être supprimé ou hors des droits de
   votre rôle. Demandez à votre administrateur.

La palette affiche **Aucun résultat pour « … »** quand rien ne correspond.

### Le groupe **Enregistrements** est absent

Saisissez d’abord au moins deux caractères. Si la recherche échoue, la palette
masque le groupe **Enregistrements** et conserve les autres groupes. Rechargez la
page s’il reste absent.

### Une commande manque dans **Actions**

Les commandes suivent votre rôle, comme la barre latérale. Si la barre latérale
n’affiche pas la page, la palette ne la propose pas non plus.

### La barre supérieure n’a pas de champ de recherche

Vous êtes dans **Builder**. Utilisez `Ctrl+K`.

## Voir aussi

- [Raccourcis clavier](/fr/use/finding/keyboard-shortcuts/) — chaque combinaison
  de touches, y compris `Ctrl+K`.
- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) —
  champ de recherche qui filtre une liste.
- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — contenu
  ouvert lorsque vous sélectionnez un résultat.
- [Le tableau de bord](/fr/use/first-day/dashboard/) — mêmes enregistrements
  récemment ouverts.
- [Libellés et texte de recherche](/fr/build/model/views/names-and-search/) —
  choix du contenu lu par la recherche.
