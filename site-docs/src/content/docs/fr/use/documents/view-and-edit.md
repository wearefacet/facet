---
type: how-to
title: Consulter et modifier un document
description: Ouvrez un enregistrement depuis une liste ou la recherche, lisez sa page, modifiez et enregistrez ses champs, puis supprimez-le si nécessaire.
audience: [user]
features: [FE-04, FE-05, FE-24, DOC-13]
sidebar:
  order: 1
verified_at: f1881aa
---

Un **document** est un enregistrement, par exemple une réservation ou un article.
Cette page présente la page détail et le formulaire de modification d’un
enregistrement. Elle explique aussi les modifications simultanées et la
suppression d’un enregistrement.

![Document de réservation ouvert sur sa page : en-tête avec les boutons d’action, champs en dessous et panneau de commentaires à droite.](/screens/use/first-day-tour-4.png)

## Avant de commencer

- **Droits de lecture et de mise à jour.** Vous devez avoir accès en lecture pour
  voir un document et accès en mise à jour pour le modifier. Un champ que votre
  rôle ne peut pas voir n’apparaît nulle part, même sur une page ouverte. Voir
  [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).
- **Les changements sont visibles immédiatement.** Ils apparaissent dès que vous
  enregistrez. Les autres pages les affichent sans rechargement manuel.

## Étapes

### 1. Ouvrez un document

Vous pouvez ouvrir le document de trois façons :

- **Depuis une liste** — sélectionnez une ligne, une carte du kanban ou une puce
  de calendrier. Un aperçu s’ouvre à côté de la liste.
- **Depuis le tableau de bord du domaine** — sélectionnez une puce sous
  **Consultés récemment**.
- **Depuis la recherche** — appuyez sur `Ctrl+K`, saisissez une partie du nom, puis
  sélectionnez l’enregistrement.

L’aperçu offre une consultation rapide. Sélectionnez **Modifier** pour ouvrir le
formulaire, ou le bouton **Ouvrir en pleine page** pour afficher la page détail.
Vous pouvez aussi envoyer l’adresse de la page à un collègue : elle ouvre le même
document.

La page détail affiche :

| Élément | Contenu |
| --- | --- |
| En-tête | Le nom de l’enregistrement, un repère de couleur, le type d’enregistrement et la version, par exemple v42. |
| Boutons | **Partager** (copie le lien), **Imprimer**, **Historique**, **Modifier** et **Actions**. |
| Contenu | Les champs et sections définis par le type d’enregistrement et disposés par son auteur. |
| Panneau latéral | Les commentaires et pièces jointes, si le type d’enregistrement les prévoit. |
| **Référencé par** | Les enregistrements qui pointent vers celui-ci. La section est masquée lorsqu’aucun lien ne pointe ici. |

Un type d’enregistrement sans mise en page conçue affiche une simple liste de
champs : un libellé et une valeur par ligne.

:::tip
Appuyez sur `E` sur la page d’un enregistrement pour ouvrir l’éditeur. Enregistrez
avec `Ctrl+S` ou `Ctrl+Enter` (`⌘S` ou `⌘Enter` sur un Mac). Ces deux raccourcis
font la même chose que le bouton **Enregistrer**.
:::

### 2. Modifiez les champs

Sélectionnez **Modifier**. Le formulaire s’ouvre avec les champs de
l’enregistrement :

![Formulaire de modification d’une réservation : les champs sont des zones de saisie, avec Enregistrer et Annuler en bas.](/screens/use/documents-1.png)

- **Texte** — les champs de texte acceptent du texte. Un champ de texte long
  accepte le markdown.
- **Liste de choix** — le champ propose ses valeurs fixes dans une liste
  déroulante.
- **Date ou période** — le champ ouvre un sélecteur. Vous saisissez la date et
  l’heure dans votre fuseau horaire ; Facet stocke la valeur en UTC (temps
  universel coordonné).
- **Montant** — le champ accepte un montant et une devise.
- **Référence** — le champ ouvre une recherche dans le type d’enregistrement lié.
- **Vrai/faux** — le champ affiche un interrupteur.

Les champs que l’auteur a marqués en lecture seule apparaissent sur la page, mais
pas dans le formulaire. Un nouvel enregistrement reçoit les valeurs par défaut
définies par l’auteur, par exemple un statut initial *draft*.

### 3. Enregistrez, puis lisez le résultat

Sélectionnez **Enregistrer**. Le bouton affiche **Enregistrement…** pendant
l’opération. Si la sauvegarde réussit, vous revenez à la page détail et le
contenu affiche les nouvelles valeurs.

Lorsque Facet refuse une valeur, le formulaire reste ouvert. Une bannière rouge en
haut indique le problème. Chaque champ invalide affiche son propre message sous la
zone de saisie. Corrigez les champs signalés, puis enregistrez à nouveau.

:::note[Une sauvegarde, une version]
Chaque sauvegarde ajoute une version à l’historique du document, avec votre nom et
l’heure. Si elle répète les mêmes valeurs dans les minutes qui suivent, Facet la
fusionne en une seule entrée. Voir
[Historique et retour arrière](/fr/use/documents/history-undo/).
:::

### 4. Travaillez sur un document qu’une autre personne modifie

Facet ne verrouille pas les documents. Deux personnes peuvent ouvrir et modifier
le même enregistrement. À chaque sauvegarde, Facet fusionne les changements dans
le document stocké, champ par champ :

- **Champs différents** — vous modifiez un champ et un collègue en modifie un
  autre : les deux changements sont appliqués.
- **Même champ** — vous le modifiez tous les deux : la dernière sauvegarde
  l’emporte. La page s’actualise automatiquement et affiche la valeur la plus
  récente.

La page suit le document en direct. Lorsqu’une automatisation ou une autre
personne le modifie, votre vue se met à jour sans rechargement. Le bouton
**Historique** montre qui a changé quoi.
[Historique et retour arrière](/fr/use/documents/history-undo/) explique comment
rétablir une version antérieure.

### 5. Lancez une action ou supprimez le document

Le bouton **Actions** liste les actions en un clic définies par le type
d’enregistrement, par exemple un changement d’étape. Sélectionnez-en une. Si elle
demande des valeurs, remplissez la boîte de dialogue et confirmez.

Un type d’enregistrement peut aussi épingler une étape sous forme de bouton dédié
sur la page. L’auteur la place avec un nœud `action` dans le modèle (voir
[Concevoir les pages document](/fr/build/model/views/document-pages/)). Les mêmes
règles s’appliquent : le bouton n’apparaît que si votre rôle autorise l’étape et si
l’état de l’enregistrement le permet.

Pour supprimer le document, ouvrez **Actions** et sélectionnez **Supprimer**. Facet
demande d’abord :

> Supprimer {name} ?
>
> Déplacé vers Corbeille — vous pouvez le restaurer jusqu’à ce que la rétention le purge.

Lorsque d’autres enregistrements référencent celui-ci, la boîte de dialogue
indique leur nombre et annonce que ces liens seront orphelins.

:::caution[La suppression retire le document immédiatement]
Facet déplace l’enregistrement vers la Corbeille. Les liens et les listes le perdent
immédiatement. Si votre rôle le permet, vous pouvez le restaurer jusqu’à ce que la
rétention le purge : utilisez le filtre **Supprimé** de la liste ou la page
d’historique du document. Voir
[Historique et retour arrière](/fr/use/documents/history-undo/).
:::

Après la suppression, Facet vous ramène à la liste. Basculez son filtre sur
**Supprimé** pour voir les enregistrements supprimés. Chacun propose un bouton
**Restaurer**.

## Exemple

Voici une modification courte d’une réservation Brightwater :

```
/rentals/Booking                  select the row for BK-2026-0002
                                  the preview opens
                                  select Edit       the form opens
                                  change Notes, select Save
                                  back on the record page
```

L’adresse du formulaire de modification est l’adresse de l’enregistrement suivie de
`/edit`.

## Dépannage

### La page indique que le document est supprimé

Quelqu’un l’a supprimé après que vous l’avez ouvert. Le message indique quand. Une
personne autorisée peut le restaurer. Voir
[Historique et retour arrière](/fr/use/documents/history-undo/).

### Le bouton **Modifier** est absent

Votre rôle ne peut pas mettre à jour ce type d’enregistrement. Vous pouvez toujours
lire, commenter et suivre les liens. Demandez le droit de mise à jour à votre
administrateur.

### La sauvegarde échoue avec un message de champ

Lisez le message sous le champ. Cas courants :

- un champ obligatoire est vide
- le texte est trop long ; le message indique la longueur maximale
- un nombre ou une date a un format incorrect
- il manque une devise dans un champ de montant

Corrigez les champs signalés, puis enregistrez à nouveau.

### Votre changement a disparu

Une autre personne a enregistré le même champ après vous ; la dernière
sauvegarde l’emporte. Ouvrez **Historique**, retrouvez votre changement et
revenez à cette version si nécessaire. Voir
[Historique et retour arrière](/fr/use/documents/history-undo/).

### Un champ affiche un code au lieu d’un nom

L’enregistrement lié est peut-être supprimé ou votre rôle ne peut pas le lire.
Contactez l’auteur du type d’enregistrement ou votre administrateur.

## Voir aussi

- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) — les
  listes depuis lesquelles vous ouvrez des enregistrements.
- [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/) — le
  panneau latéral de la page d’un enregistrement.
- [Historique et retour arrière](/fr/use/documents/history-undo/) — lisez les
  versions et rétablissez-en une.
- [Recherche et palette de commandes](/fr/use/finding/search/) — le troisième moyen
  d’ouvrir un enregistrement.
- [Le journal des mutations](/fr/admin/under-the-hood/change-log/) — ce que Facet
  enregistre à chaque sauvegarde, pour approfondir d’un niveau.
- [Documents, doctypes et projections](/fr/build/deeper/documents-and-projections/) —
  la vue complète, pour les curieux.
- [Types de champs](/fr/reference/field-types/)
