---
type: how-to
title: Listes, filtres et vues enregistrées
description: Ouvrez une liste en tableau, kanban, calendrier ou grille, filtrez-la et enregistrez une vue à rouvrir en un clic.
audience: [user]
features: [FE-03, FE-08, DOM-21, DOM-30, FE-23, FE-25]
sidebar:
  order: 1
verified_at: f1881aa
---

Votre travail se passe dans des listes. Chaque type d’enregistrement en ouvre
une. Choisissez la disposition adaptée :

- **Tableau** pour consulter le détail et trier.
- **Kanban** lorsque le travail avance par étapes.
- **Calendrier** lorsque les dates sont importantes.
- **Grille** pour saisir et nettoyer des données comme dans un tableur.

Filtrez la liste, puis enregistrez sa configuration comme une **vue**. Une vue
est un onglet nommé que vous rouvrez en un clic. Gardez-la pour vous ou
partagez-la avec votre équipe.

## Avant de commencer

- [Visite de l’espace de travail](/fr/use/first-day/) — emplacement de la barre
  latérale, de la barre supérieure et de vos enregistrements.

## Ouvrir une liste

Ouvrez un domaine dans la barre latérale, puis sélectionnez un type
d’enregistrement. La liste s’ouvre sur la première vue enregistrée, sous forme
d’onglet au-dessus du tableau :

![Liste de clients de Tom : tableau de sociétés avec les onglets de vue au-dessus et la barre d’outils de filtrage en haut.](/screens/use/finding-lists-1.png)

Un type d’enregistrement sans vue enregistrée affiche un écran initial : une
carte par disposition. Choisissez une carte pour créer la première vue. Ensuite,
chaque onglet porte une icône — tableau, kanban, calendrier ou grille — qui
indique son contenu.

## Les quatre dispositions

| Disposition | Ce qu’elle affiche | À quoi elle sert |
|---|---|---|
| **Tableau** | Une ligne par enregistrement, une colonne par champ | Le détail, le tri et le traitement de nombreux enregistrements |
| **Kanban** | Des cartes regroupées en colonnes, une colonne par statut ou par étape | Le travail qui avance : tickets, réservations |
| **Calendrier** | Des enregistrements placés sur une grille mensuelle ou hebdomadaire selon un champ de date | Réservations, échéances, plannings |
| **Grille** | La liste sous forme de tableur : une ligne par enregistrement, une cellule sélectionnable par champ | La saisie et le nettoyage, la copie vers Excel ou Sheets et le collage depuis ces outils |

Chaque disposition répond à un besoin différent. Lucía utilise le kanban de
maintenance. Chaque ticket se trouve dans la colonne qui correspond à son état.
Elle déplace une carte quand le travail avance. Déplacer une carte nécessite le
droit de modifier des enregistrements, comme le bouton **Modifier**.

![Kanban de maintenance de Lucía : cinq cartes de tickets regroupées en colonnes par statut.](/screens/use/finding-lists-2.png)

Le calendrier place les enregistrements sur les jours où ils ont lieu. Basculez
entre **Mois** et **Semaine**, et déplacez-vous avec **Précédent**, **Suivant**
et **Aujourd’hui**. Pour un jour chargé, les entrées sont regroupées dans une
pastille, par exemple `4 documents`. Sélectionnez-la pour les lister.

![Calendrier des réservations de Nadia pour décembre : réservations placées sur leurs plages de dates.](/screens/use/finding-lists-3.png)

La grille fonctionne comme un tableur. Sélectionnez une cellule et saisissez une
valeur : la modification est enregistrée. Sélectionnez une plage et copiez-la
vers Excel ou Google Sheets, ou collez un bloc copié depuis ces outils. Si
l’auteur de la vue a ajouté un résumé à une colonne, celle-ci affiche son nombre,
sa somme ou sa moyenne sous les lignes. Sur une cellule sélectionnée, `Enter`
ouvre l’enregistrement dans l’aperçu. Sur un champ modifiable, la saisie commence
la modification à la place.

Dans chaque disposition, la sélection d’une ligne, d’une carte ou d’une pastille
ouvre un aperçu à côté de la liste. L’aperçu affiche au-dessus des champs le
compte qui a créé l’enregistrement et celui qui l’a modifié en dernier. Il
propose **Modifier** et **Ouvrir en pleine page**.

## Filtrer la liste

Les filtres ne gardent que les enregistrements dont vous avez besoin :

1. Sélectionnez **+ Ajouter un filtre** dans la barre d’outils. Un menu liste les
   champs que vous pouvez filtrer.
2. Sélectionnez un champ. Une pastille apparaît dans la barre d’outils avec la
   comparaison et un champ de valeur.
3. Choisissez la comparaison et saisissez une valeur. La liste se met à jour
   pendant la saisie.

Le menu propose uniquement les comparaisons prises en charge par le champ :

| Vous voulez | La pastille affiche | Convient à |
|---|---|---|
| Une correspondance exacte | `is` ou `=` | Texte, listes de choix, références, nombres, dates |
| Une exclusion exacte | `is not` ou `≠` | Les mêmes champs |
| Un seuil | `>`, `≥`, `<`, `≤` | Nombres, dates, montants |
| Une plage | `between` | Deux bornes, par exemple une plage de dates |
| Plusieurs valeurs à la fois | `is any of` / `is in` | Listes de choix et références — un sélecteur recherche les enregistrements cibles |
| Une partie de mot | `contains` | Texte, sans distinction de casse |

Deux types de pastilles restent inactifs tant que vous ne les remplissez pas :
`between` exige deux bornes et `is any of` au moins une valeur. Ce comportement
est volontaire : une plage incomplète masquerait sinon des lignes sans
avertissement.

Le champ de recherche à gauche de la barre d’outils agit comme un filtre
supplémentaire. Il recherche une partie du nom de l’enregistrement, sans
distinction de casse. Appuyez sur `/` pour l’atteindre.

Toutes les listes comportent aussi deux colonnes système, **Créé par** et **Mis
à jour par**. Elles affichent le compte qui a créé l’enregistrement et celui qui
l’a modifié en dernier ; **Système** s’affiche quand aucune personne n’est à
l’origine de l’action. Filtrez-les comme du texte : `is`, `is not` ou `contains`.

## Agir sur plusieurs enregistrements

Cochez les cases à côté des enregistrements à modifier. Une barre apparaît dans
la barre d’outils avec le nombre, par exemple `3 sélectionné(s)`, et un bouton par
action autorisée :

- **Supprimer** supprime tous les enregistrements sélectionnés. Une boîte de
  dialogue demande confirmation et les enregistrements sont déplacés dans la
  corbeille comme lors de toute suppression.
- Un bouton apparaît pour chaque action définie par le type d’enregistrement. Si
  l’action demande des valeurs, une boîte de dialogue les collecte et applique
  la même réponse à chaque enregistrement sélectionné.
- **Effacer la sélection** décoche toutes les lignes.

Les actions s’exécutent une par une sur les enregistrements. Un enregistrement
que votre rôle ne peut pas modifier reste sélectionné. Le message de confirmation
indique le résultat, par exemple `2 mis à jour, 1 en échec`. La sélection est effacée
lorsque vous changez de page, de tri ou de filtres : une ligne masquée ne reçoit
donc aucune action par accident. Les kanbans, les calendriers, la corbeille et
les types d’enregistrement système (core, iam, app) ne proposent pas cette barre.

## Trier et changer de page

Dans le tableau, sélectionnez un en-tête de colonne pour trier, puis
sélectionnez-le à nouveau pour inverser l’ordre. La petite flèche indique le
sens. Les en-têtes de la grille trient de la même façon. Les cartes du kanban et
du calendrier suivent l’ordre enregistré dans la vue.

Sous le tableau, la pagination permet de changer de page. Le libellé, par exemple
`1–25 sur 340`, indique votre position. Le nombre est plafonné à 1000. Au-delà, la
liste affiche `1000+` ; les filtres réduisent ce nombre.

## Utiliser la liste au clavier

Vous pouvez utiliser la liste au clavier comme à la souris. `j` et `k`, ou les
touches fléchées, déplacent le surlignage dans les lignes. `Enter` ouvre
l’enregistrement surligné, d’abord dans l’aperçu, puis en page complète. `Esc`
retire le surlignage et `/` atteint le champ de recherche. `C` crée un
enregistrement de ce type. Les touches de lettres sont inactives pendant la
saisie ; elles ne fonctionnent donc jamais depuis un champ de texte. Dans la
grille, les touches fléchées déplacent la cellule sélectionnée. `Enter` ouvre
l’enregistrement ou commence la modification sur un champ modifiable.

## Enregistrer la configuration comme vue

Une vue conserve la disposition, les filtres et, pour un tableau, les colonnes et
leur ordre. Créez-la une fois, puis rouvrez-la en un clic :

1. Sélectionnez le **+** à côté des onglets (**Créer une nouvelle vue**).
2. Choisissez le type de vue : Tableau, Kanban, Calendrier ou Grille.
3. Nommez-la, par exemple `My open deals`.
4. Choisissez le périmètre. **Personnelle** signifie que vous seul la voyez.
   **Générale** signifie que toute l’équipe la partage.
5. Réglez les détails : les colonnes pour un tableau, les colonnes pour un
   kanban, le champ de date pour un calendrier, les colonnes et leurs totaux
   pour une grille. Les filtres se règlent à l’étape **Filtres**.
6. Sélectionnez **Créer la vue**.

Une nouvelle vue est personnelle par défaut : vous seul la voyez. Certains rôles
ne peuvent créer que des vues personnelles. Si vous ne pouvez pas choisir
**Générale**, demandez à votre administrateur. Les filtres restent actifs
pendant la modification : la vue enregistre ce que vous voyez.

**Modifier une vue.** Sélectionnez **Modifier la vue actuelle** à côté des
onglets. Les modifications s’appliquent à tous les utilisateurs de la vue.
Coordonnez-vous avec votre équipe avant de modifier une vue partagée.

**Supprimer une vue.** Sélectionnez **Supprimer la vue actuelle**. Une vue
enregistrée disparaît pour tous les comptes. Supprimez une vue générale
uniquement avec l’accord de l’équipe.

:::caution[Le périmètre ne change pas]
Le périmètre d’une vue ne change jamais. Pour partager une vue personnelle avec
l’équipe, créez une copie générale avec les mêmes réglages, puis supprimez la
vue personnelle.
:::

## Épingler une vue

Sélectionnez le contrôle d’épinglage à côté des onglets pour épingler la vue
active. Une vue épinglée apparaît comme une carte sur le tableau de bord du
domaine. Vous pouvez donc ouvrir votre liste quotidienne en un clic depuis
l’accueil. Sélectionnez à nouveau le contrôle pour désépingler.

## Partager une vue par un lien

L’adresse d’une liste conserve la vue ouverte. Un collègue qui ouvre le lien
retrouve donc la même liste filtrée :

```
https://facet.localhost:3443/rentals/Booking?view=calendar
```

La partie après `view=` est le nom de la vue en minuscules avec des tirets bas.
Toute personne qui possède le lien et le droit de lire les enregistrements voit
la même liste. Le droit de lecture reste nécessaire : un lien n’ouvre jamais des
enregistrements masqués par le rôle.

## Restaurer un enregistrement supprimé

En haut de la liste, passez l’interrupteur d’**En direct** à **Supprimé** pour
afficher les enregistrements placés dans la corbeille. Sélectionnez **Restaurer**
sur une ligne pour le restaurer. La restauration nécessite le droit de modifier
des enregistrements. Facet conserve les enregistrements supprimés jusqu’à ce que la
rétention les purge. Vous pouvez donc corriger une erreur de suppression pendant
cette période.

## Dépannage

### La liste est vide

Commencez par les filtres. Retirez chaque pastille une par une : une pastille
sans valeur exclut tous les enregistrements. Vérifiez ensuite la vue elle-même :
une vue enregistrée applique ses propres filtres avant les vôtres. Changez
d’onglet pour comparer. Toujours vide ? Passez l’interrupteur sur **Supprimé** ;
les enregistrements peuvent être dans la corbeille. S’ils sont absents des
listes **En direct** et **Supprimé**, demandez à votre administrateur : votre
rôle ne permet peut-être pas d’y accéder.

### Un champ manque dans le menu **+ Ajouter un filtre**

Le menu affiche uniquement les champs que l’auteur du domaine a rendus filtrables
et que votre rôle peut lire. Demandez à l’auteur du domaine ou à votre
administrateur.

### Le filtre ne renvoie rien

Vérifiez d’abord l’orthographe. `contains` recherche une partie de mot, mais un
filtre `is` exige la valeur exacte — `open`, pas `Open`. Vérifiez ensuite une
pastille `between` : une borne vide exclut tous les enregistrements. Remplissez
d’abord **De**.

### Vous ne pouvez ni créer ni modifier une vue

Votre rôle ne permet pas de modifier les vues. Vous pouvez encore utiliser les
vues partagées par votre équipe. Demandez à votre administrateur — voir
[Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/) pour comprendre
ce contrôle.

### Une colonne de kanban compte plus d’enregistrements qu’elle n’en liste

Le nombre affiché compte toute la colonne, mais le kanban ne montre que la
première page. Sélectionnez **Afficher plus** en bas de la colonne pour charger
la page suivante.

### Le calendrier est vide

La vue utilise un champ de date. Les enregistrements sans valeur dans ce champ
n’apparaissent pas. Ouvrez **Modifier la vue actuelle** et vérifiez le champ de
date. Déplacez-vous ensuite vers le bon mois avec **Aujourd’hui** et les flèches.

## Voir aussi

- [Le tableau de bord](/fr/use/first-day/dashboard/) — emplacement de vos vues
  épinglées.
- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — contenu
  ouvert depuis une ligne ou une carte.
- [Recherche et palette de commandes](/fr/use/finding/search/) — recherche dans
  tous les domaines.
- [Raccourcis clavier](/fr/use/finding/keyboard-shortcuts/) — raccourcis des
  listes et de l’espace de travail.
- [Importer et exporter des données](/fr/use/documents/import-export/) — export
  exact du contenu du tableau.
- [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/) — raison de
  l’absence de certains enregistrements et champs.
- [Listes, kanban et calendriers (pour les auteurs)](/fr/build/model/views/lists-boards-calendars/) —
  création de ces vues par l’auteur du domaine.
