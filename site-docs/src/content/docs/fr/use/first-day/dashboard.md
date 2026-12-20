---
type: how-to
title: Le tableau de bord
description: Ouvrez le tableau de bord, lisez ses cartes et rejoignez vos enregistrements en quelques clics.
audience: [user]
features: [FE-02, APP-12]
sidebar:
  order: 3
verified_at: eee55a2
---

Le tableau de bord est la page que Facet ouvre après la connexion. Il vous
accueille par votre prénom, affiche votre rôle actif et propose des cartes vers
chaque domaine que vous pouvez lire. Chaque domaine possède son propre tableau
de bord avec vos vues épinglées et les derniers enregistrements ouverts.
Commencez votre travail quotidien ici.

## Avant de commencer

- **Un compte.** Vous avez besoin d’un compte Facet. Voir
  [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/).
- **Les bonnes cartes.** Votre rôle détermine les cartes visibles. Les domaines
  que votre rôle ne permet pas de lire restent masqués. Voir
  [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

## La page d’accueil

Ouvrez l’adresse de votre instance et connectez-vous. La page d’accueil affiche,
de haut en bas :

![Page d’accueil de Nadia avec la salutation, les surfaces clés et les cartes de domaine.](/screens/use/first-day-tour-1.png)

| Partie | Ce qu’elle montre |
| --- | --- |
| Salutation | Votre prénom et votre rôle, par exemple *Manager*. |
| Surfaces clés | Des liens vers les zones autorisées par votre rôle, comme **Builder**. Les liens non autorisés restent masqués. |
| Applications | Une carte par app exploitée par votre organisation ; la section est masquée quand il n’y en a aucune. Une carte que votre rôle ne peut pas ouvrir affiche un message de verrouillage. |
| Brouillons en cours | Les brouillons de domaine sur lesquels vous ou votre équipe travaillez, avec une coche quand ils sont prêts à publier. |
| Domaines | Une carte par domaine que vous pouvez lire, par exemple *Equipment* ou *Rentals*. |

Sélectionnez une carte de domaine pour ouvrir son tableau de bord.

:::note
Lorsque votre rôle peut créer des types d’enregistrement, la section Domaines
affiche un petit bouton d’ajout sur chaque carte de domaine. Il ouvre la boîte
de dialogue de création d’un type d’enregistrement. Créez les brouillons et
configurez les domaines dans **Builder** ; voir
[Construire des domaines](/fr/build/).
:::

Quand votre compte ne peut lire aucun domaine, la section Domaines affiche une
carte de première utilisation : *« Aucun domaine disponible »*, avec une note
invitant à contacter votre administrateur.

## Le tableau de bord du domaine

Le tableau de bord du domaine présente un seul domaine : ses types
d’enregistrement, les vues que vous avez épinglées et les derniers
enregistrements que vous avez ouverts.

![Tableau de bord du domaine Rentals de Nadia : en-tête avec les comptes, vues épinglées, pastilles Consultés récemment et liste des types d’enregistrement.](/screens/use/first-day-dashboard-1.png)

| Section | Ce qu’elle montre |
| --- | --- |
| En-tête | Le nom du domaine et le nombre de ses types d’enregistrement et d’enregistrements. |
| Vues épinglées | Une carte par vue épinglée, avec le type de vue (tableau, kanban ou calendrier) et le nombre d’enregistrements. Sélectionnez une carte pour ouvrir la liste. |
| Consultés récemment | Des pastilles pour les derniers enregistrements ouverts dans ce domaine, du plus récent au plus ancien. |
| Types d’enregistrement | Chaque type avec son nombre d’enregistrements et des liens vers ses vues enregistrées. |

:::tip
Épinglez les vues que vous utilisez chaque jour. Ouvrez une vue sur une page de
liste et sélectionnez le contrôle d’épinglage à côté des onglets. La vue
apparaît alors sur ce tableau de bord. Voir
[Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/).
:::

## Étapes

### 1. Ouvrez votre liste quotidienne

Connectez-vous, sélectionnez une carte de domaine, puis une vue épinglée. La
liste s’ouvre avec cette vue active. C’est le chemin le plus court vers votre
travail quotidien.

### 2. Rouvrez un enregistrement récent

Ouvrez le tableau de bord du domaine et sélectionnez une pastille sous
**Consultés récemment**. L’enregistrement s’ouvre. Chaque pastille montre le nom
de l’enregistrement et le temps écoulé depuis votre dernière ouverture, par
exemple `10m` ou `hier`.

### 3. Trouvez un type d’enregistrement

Ouvrez le tableau de bord du domaine et lisez la liste des types
d’enregistrement. Elle montre chaque type avec son nombre d’enregistrements. Un
type qui contient plus de 1000 enregistrements affiche `1000+`.

1. Sélectionnez le nom du type pour ouvrir sa liste.
2. Vous pouvez aussi sélectionner une vue enregistrée en dessous.

Au-delà de six types d’enregistrement, la liste montre les six premiers et un
bouton **Afficher N de plus**. Sélectionnez-le pour voir le reste.

## Exemple

Exemple de parcours quotidien dans le domaine Brightwater *Rentals* :

```
/                      sélectionnez la carte Rentals
/rentals               sélectionnez le type Booking, ou sa vue Calendrier
/rentals/Booking       la liste des réservations s’ouvre — le travail du jour commence ici
```

## Dépannage

### Une carte de domaine manque

Votre rôle ne permet pas de lire ce domaine. Demandez à votre administrateur.
Les brouillons encore modifiés par un collègue sont également masqués. Un
domaine publié s’affiche toujours.

### La section Vues épinglées est vide

Vous n’avez encore épinglé aucune vue. La section affiche : *« Épinglez une vue
et elle apparaîtra ici. »*

1. Ouvrez une liste.
2. Sélectionnez une vue.
3. Sélectionnez le contrôle d’épinglage.

### La section Consultés récemment est vide

Vous n’avez encore ouvert aucun enregistrement dans ce domaine ou votre
navigateur a effacé son stockage. La section affiche : *« Les documents que vous
ouvrez apparaîtront ici. »*

### Un compte affiche un tiret au lieu d’un nombre

Le compte n’est pas encore chargé ou votre rôle ne peut pas compter ce type
d’enregistrement. Le nombre s’affiche lorsque les données arrivent.

## Voir aussi

- [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) — accès au
  tableau de bord.
- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) —
  contenu d’une vue épinglée.
- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) —
  contenu ouvert par une pastille récente.
- [Domaines : où se trouvent vos données](/fr/discover/how-it-works/domains/) —
  raison d’un tableau de bord par domaine.
- [Raccourcis clavier](/fr/use/finding/keyboard-shortcuts/) — navigation sans
  souris.
