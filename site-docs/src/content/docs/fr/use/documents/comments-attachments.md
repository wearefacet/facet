---
type: how-to
title: Commentaires et pièces jointes
description: Commentez un document et joignez des fichiers dans le panneau latéral de sa page détail.
audience: [user]
features: [DOM-06, FE-04]
sidebar:
  order: 2
verified_at: f1881aa
---

Le panneau latéral accompagne la page d’un document. Utilisez-le pour échanger
des commentaires et conserver les fichiers joints. Les commentaires acceptent le
markdown : vous pouvez mettre en forme le texte, mentionner des personnes et lier
d’autres documents.

![Page d’un ticket de maintenance avec le panneau latéral à droite : les onglets Comments and Attachments au-dessus du fil de discussion et de la zone de saisie.](/screens/use/documents-2.png)

## Avant de commencer

- **Accès en lecture.** Vous devez avoir accès en lecture au document. Sans cet
  accès, Facet n’affiche ni le document ni le panneau.
- **Droits de création.** Vous devez avoir le droit de création sur le type
  d’enregistrement pour commenter ou joindre un fichier. Un droit manquant masque
  les commandes de cette page.
- **Listes du panneau.** Le type d’enregistrement définit les listes du panneau.
  Sans liste, le panneau n’affiche qu’une seule colonne.

## Étapes

### 1. Ouvrez le panneau latéral

Ouvrez un document. Le panneau se trouve à droite de la page et reste fixe
pendant le défilement du document.

Un type d’enregistrement peut définir plusieurs listes, par exemple Comments and
Attachments. Chaque liste devient alors un onglet avec un compteur. Le compteur
change lorsque vous ajoutez ou retirez une entrée.

Dans une fenêtre de 1100 pixels ou moins, le panneau passe sous le
document.

### 2. Écrivez un commentaire

Ouvrez l’onglet **Comments**. La zone de saisie reste en bas et visible pendant
le défilement du fil.

Utilisez le mode **Écrire**. L’éditeur propose des titres, des tableaux, du code
et des liens. Sélectionnez **Aperçu** pour lire le résultat, ou **Markdown** pour
modifier le texte brut.

Pour insérer un fichier dans un commentaire, déposez-le ou collez-le dans
l’éditeur. Une image apparaît dans le commentaire. Un autre fichier apparaît sous
forme de lien. Facet téléverse le fichier lors de l’envoi.

Sélectionnez **Commenter** pour envoyer. Pendant l’enregistrement, le bouton
affiche **Publication…**. Le commentaire rejoint alors la fin du fil avec votre
nom, votre image et l’heure.

:::tip[Envoi rapide]
Appuyez sur Enter pour envoyer un commentaire. Appuyez sur Shift+Enter pour
commencer une nouvelle ligne.
:::

### 3. Mentionnez une personne ou liez un document

Saisissez `@`, puis les premières lettres d’un nom. Une liste de personnes et de
documents s’ouvre. Vous pouvez aussi saisir `[[` pour ouvrir la même liste.

Choisissez une entrée. L’éditeur insère une pastille qui affiche le nom actuel de
la personne ou du document. La personne mentionnée reçoit une notification.

Les mentions ne fonctionnent pas seulement dans les commentaires. Chaque champ de
texte long d’un enregistrement, comme une note ou une description, accepte la même
mention `@`. Utilisez le sélecteur de l’éditeur ou écrivez le markdown à la main :
la personne mentionnée reçoit une notification dans les deux cas.

La liste commence par le domaine du document. Utilisez la ligne **Tous les
domaines** pour rechercher partout. Appuyez sur Esc pour fermer la liste ; le
texte saisi reste affiché.

La liste ne s’ouvre pas si `@` se trouve dans un mot, par exemple dans une
adresse.

### 4. Répondez, modifiez ou supprimez un commentaire

**Répondre.** Sélectionnez **Reply** sur le commentaire. Une pastille au-dessus de
la zone de saisie affiche **Réponse à** et le nom. Saisissez votre réponse et
sélectionnez **Commenter**. Pour annuler, sélectionnez le bouton d’annulation de
la pastille.

Facet imbrique les réponses sous le commentaire auquel elles répondent.
L’imbrication s’affiche sur trois niveaux. Au-delà, la réponse remonte dans le fil
et porte la mention *en réponse à*. Un fil avec des réponses affiche **Développer
les réponses** ou **Réduire les réponses**, avec leur nombre.

**Modifier.** Sélectionnez **Modifier** sur votre commentaire. Modifiez le texte,
puis sélectionnez **Enregistrer**.

**Supprimer.** Sélectionnez **Supprimer**, puis confirmez. Facet demande une
confirmation, car la suppression est irréversible. Si le commentaire supprimé a
des réponses, Facet les conserve et affiche un espace réservé à sa place.

Ces commandes apparaissent sur vos propres commentaires, selon votre rôle. Facet
vérifie à nouveau vos droits lors de l’enregistrement.

### 5. Joignez un fichier

Ouvrez l’onglet **Attachments** et sélectionnez **Choisir un fichier**. Le champ
du nom reprend le nom du fichier. Modifiez-le si nécessaire.

Sélectionnez **Joindre**. Pendant le téléversement, le bouton affiche **Ajout en
cours…**. Le fichier apparaît alors dans la liste avec son type, sa taille, l’heure
et le compte qui l’a téléversé.

| Règle | Détail |
| --- | --- |
| Taille maximale | 50 Mo par défaut. Votre administrateur définit la limite. |
| Types de fichiers | Tous |
| Contenu identique | Facet ne stocke qu’une copie du contenu et la réutilise. |
| Stockage | Facet conserve les octets du fichier dans son stockage de fichiers, en dehors du document. |

### 6. Téléchargez, renommez ou retirez une pièce jointe

**Télécharger.** Sélectionnez la commande de téléchargement sur la ligne. Le
fichier s’ouvre dans un nouvel onglet. Facet vérifie votre accès à chaque
téléchargement.

**Renommer.** Sélectionnez la commande de renommage, modifiez le nom de la pièce
jointe, puis enregistrez.

**Retirer.** Sélectionnez la commande de suppression, puis confirmez.

:::caution[La suppression est définitive]
Quand vous confirmez la suppression, la pièce jointe disparaît du document.
Facet demande : « Supprimer cette pièce jointe ? Cette action est irréversible. »
:::

## Exemple

Chez Brightwater, Lucía signale un dommage sur un ticket et demande à Tom
d’appeler le client. En mode **Écrire**, elle saisit `@` et choisit Tom dans la
liste. En mode **Markdown**, le même commentaire s’écrit ainsi :

```markdown
Generator casing cracked near the exhaust. [@Tom Aaland](urn:facet:iam:Account:06H1FKYQFRDS3FBJ6HTX6FNQAE) — please call the client before Friday.

| Check | Result |
| ----- | ------ |
| Fuel level | Half tank |
| Hours run | 412 |
```

La pastille continue de fonctionner lorsque le nom affiché de Tom change. Tom
reçoit une notification.

## Dépannage

### Le panneau n’apparaît pas

Le type d’enregistrement ne définit aucune liste pour le panneau. Demandez à
l’auteur du domaine d’ajouter des commentaires au type. Voir
[Ajouter des commentaires et des pièces jointes](/fr/build/model/relations/comments-attachments/).

Dans une fenêtre étroite, le panneau se trouve sous le document.

### La zone de saisie n’apparaît pas

Votre rôle ne permet pas de commenter ce type d’enregistrement. Facet affiche :
« Vous ne pouvez pas commenter ce document. » Demandez le droit de commenter à
votre administrateur.

### Facet refuse le fichier

1. Vérifiez la taille du fichier. Elle dépasse peut-être la limite. La limite par
   défaut est de 50 Mo. Utilisez un fichier plus petit ou demandez à votre
   administrateur d’augmenter la limite.
2. Vérifiez vos droits. Il manque peut-être aussi à votre rôle le droit de joindre
   des fichiers. Facet affiche alors : « Vous ne pouvez pas joindre de fichiers à
   ce document. »

### Le bouton **Modifier** est absent

Vous ne pouvez modifier que vos propres commentaires. Un rôle de modérateur peut
agir sur tous les commentaires. Si vous avez besoin de ce droit, demandez-le à
votre administrateur.

## Voir aussi

- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — ouvrez
  et modifiez le document qui contient le panneau.
- [Notifications](/fr/use/notifications/) — ce que reçoit une personne lorsque
  vous la mentionnez.
- [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/) — les
  vérifications derrière chaque commentaire, téléversement et téléchargement.
- [Sécurité et gouvernance](/fr/discover/security/) — qui peut lire et modifier
  des documents.
- [Ajouter des commentaires et des pièces jointes](/fr/build/model/relations/comments-attachments/) —
  comment un auteur de domaine ajoute une liste de panneau à un type
  d’enregistrement.
- [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/)
