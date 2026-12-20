---
type: how-to
title: Importer et exporter des données
description: Importez des documents depuis des fichiers CSV ou JSON et exportez ce qu’affiche une liste.
audience: [user]
features: [FE-18, DOC-11]
sidebar:
  order: 4
verified_at: eee55a2
---

Chaque page de liste affiche **Exporter** et **Importer** dans sa barre d’outils.

![Liste de clients avec les commandes Exporter et Importer dans la barre d’outils.](/screens/use/documents-4.png)

- **Exporter** écrit les documents de la liste dans un fichier CSV (valeurs
  séparées par des virgules) ou JSON (JavaScript Object Notation).
- **Importer** lit ce type de fichier et crée ou met à jour des documents.

Les deux opérations s’exécutent en arrière-plan. Facet communique le résultat à la
fin du traitement.

## Avant de commencer

- **Exporter** nécessite un accès en lecture à la liste.
- **Importer** nécessite à la fois les accès de création et de mise à jour. Facet
  refuse l’intégralité du fichier si l’un manque.
- **Le fichier le plus sûr** est celui que vous avez exporté depuis la même liste.

:::caution
L’import applique des changements aux documents réels. Facet applique
l’intégralité du fichier ou aucun changement. La première ligne invalide arrête
l’import : aucune ligne du fichier n’est écrite.
:::

## Étapes

### 1. Exportez tous les documents d’une liste

1. Ouvrez la page de la liste.
2. Sélectionnez **Exporter** dans la barre d’outils.
3. Sélectionnez **Exporter en CSV** pour un tableur, ou **Exporter en JSON** pour
   une copie structurée complète.
4. Facet lance le traitement en arrière-plan et affiche : « Export lancé — le lien
   vers le fichier arrivera ici dès qu’il sera prêt. »
5. Lorsque le fichier est prêt, sélectionnez **Télécharger** dans le message. Le
   même lien apparaît dans vos notifications.

Le fichier contient :

- tous les documents de la liste que votre compte peut voir
- une première colonne `id` contenant l’identifiant de chaque document
- aucun champ masqué par votre rôle
- les données telles qu’elles étaient à un instant donné. Facet lit la liste en un
  seul instantané.

### 2. Exportez la vue actuelle du tableau

L’option de menu **Exporter la vue courante en CSV** exporte ce que le tableau affiche :

- les colonnes affichées, dans leur ordre
- les filtres et le tri appliqués
- les cellules de date et d’heure dans votre fuseau horaire d’affichage

1. Définissez les colonnes, les filtres et le tri de la liste.
2. Sélectionnez **Exporter**, puis **Exporter la vue courante en CSV**.
3. Téléchargez le fichier comme à l’étape 1.

:::note
Un fichier de vue sert à la lecture, pas à un nouvel import. Facet écrit les
cellules de date et d’heure sans fuseau horaire ; l’import de ce fichier échoue
donc à la validation. Utilisez **Exporter en CSV** pour créer un fichier destiné à
l’import.
:::

### 3. Importez des documents depuis un fichier

1. Ouvrez la page de la liste.
2. Sélectionnez **Importer** dans la barre d’outils.
3. Sélectionnez **Choisir un fichier .csv ou .json**, puis sélectionnez votre
   fichier.
4. Facet affiche le nombre de lignes. Vérifiez-le.
5. Sélectionnez **Importer**. La boîte de dialogue confirme : « Import de 12
   lignes en cours — le résultat arrivera dans vos notifications. »
6. Vous pouvez fermer la boîte de dialogue et continuer à travailler. Le résultat
   apparaît aussi dans vos notifications.

Un import réussi affiche un rapport, par exemple : **3 créée(s) · 2 mise(s) à
jour · 1 ignorée(s)**.

Facet associe chaque ligne grâce à son `id` :

- Une ligne avec un `id` met à jour le document correspondant.
- Une ligne sans `id` crée un document. Facet génère son identifiant.
- Une ligne dont l’`id` correspond à un document supprimé est ignorée. L’import ne
  restaure pas les documents supprimés.

:::tip
Pour mettre à jour quelques documents, exportez d’abord la liste. Modifiez les
cellules du fichier, conservez la colonne `id` inchangée, puis importez à nouveau
le fichier.
:::

### 4. Déplacez un domaine entier (auteurs)

Les auteurs de domaine peuvent transférer la structure d’un domaine entre des
instances. Dans l’espace **Configurer**, ouvrez la liste des domaines. L’option
**Importer un bundle** se trouve dans l’en-tête de la page. L’import peut créer le
domaine sous un nouveau nom ou le fusionner avec un domaine existant. Un bundle
contient uniquement des définitions ; les documents ne sont pas transférés. Voir
[Déplacer des domaines avec des bundles](/fr/build/model/bundles/).

## Règles pour les fichiers

Deux règles de cellule sont importantes lorsque vous modifiez un fichier exporté
dans un tableur :

- **Les cellules de montant indiquent leur devise**, par exemple `EUR 1200`.
  Conservez la devise lors de la modification.
- **Un texte qui commence par un symbole reçoit un garde-fou.** Facet ajoute
  un `'` initial devant un texte qui commence par `=`, `+`, `-` ou `@`. Le tableur
  affiche ainsi le texte sans le traiter comme une formule. L’import retire un `'`
  initial. Conservez-le tel quel.

Le fichier doit aussi respecter les règles suivantes :

- Une cellule vide efface le champ lors d’une mise à jour. Une colonne omise laisse
  le champ inchangé.
- Un champ de fichier exporte uniquement son identifiant. Le contenu du fichier
  n’est pas transféré.
- Les commentaires, pièces jointes, documents enfants et autres données du panneau
  ne sont pas transférés de cette manière.
- Un document écrit avant la dernière modification de la définition de la liste
  est exporté dans son ancienne forme stockée.

| Limite | Règle |
| --- | --- |
| Taille du fichier | Un fichier de plus de 50 Mo est refusé. 50 Mo est la valeur par défaut ; votre instance peut utiliser une autre limite. |
| Fenêtre de téléchargement | Facet conserve les fichiers d’export pendant 30 jours par défaut. Passé ce délai, le lien cesse de fonctionner. |
| Clé de correspondance | La colonne `id` est la seule clé de correspondance. Facet ne peut pas associer les lignes par nom ou par un autre champ. |

## Exemple

Chez Brightwater, l’ancien tableur des équipements devient Items. Lucía exporte la
liste Item avec **Exporter en CSV**. Elle colle les lignes de l’ancien tableur dans
le fichier et retire les cellules `id`. Chaque ligne sans `id` crée ainsi un
enregistrement. Elle importe ensuite le fichier dans la liste Item. Le rapport
indique **40 créée(s) · 0 mise(s) à jour · 0 ignorée(s)**. La colonne des numéros
de série reste unique : un doublon arrêterait l’intégralité du fichier.

Chaque ligne importée apparaît dans l’historique des documents sous le nom
*import*. Vous pouvez ainsi toujours retracer les changements apportés par un
fichier.

## Dépannage

### Aucun document n’est importé

Par exemple : « Rien n’a été importé. » avec « Ligne 3, champ amount : … ».

La validation d’une ligne a échoué. Aucun changement n’a été écrit. Corrigez cette
ligne, puis soumettez à nouveau le fichier.

### Le fichier ne correspond pas à l’en-tête

Par exemple : `row 2: has 3 cells but the header declares 2 columns`.

Facet vérifie la structure du fichier avant de lancer le traitement. Le message
indique la ligne en faute. Corrigez-la, puis importez à nouveau. La même
vérification préalable refuse les colonnes inconnues de la liste.

### L’export a échoué

Par exemple : « Échec de l’export — consultez les notifications pour connaître
l’erreur. »

Le traitement a échoué après son démarrage.

1. Ouvrez **Notifications** et lisez l’erreur.
2. Corrigez la cause, puis exportez à nouveau.

### Le lien **Télécharger** ne fonctionne plus

Le fichier a expiré. Facet ne conserve les fichiers d’export que pendant une durée
limitée. Exportez à nouveau.

### Le rapport indique des lignes ignorées

Ces valeurs d’`id` correspondent à des documents supprimés. L’import ne restaure
pas les documents supprimés.

1. Restaurez-les d’abord depuis la corbeille.
2. Importez à nouveau.

## Voir aussi

- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) — la vue
  actuelle détermine ce que **Exporter la vue courante en CSV** exporte.
- [Notifications](/fr/use/notifications/) — les traitements terminés y déposent le
  lien de téléchargement.
- [Historique et retour arrière](/fr/use/documents/history-undo/) — chaque ligne
  importée apparaît dans l’historique du document.
- [Import/export en masse via l’API](/fr/build/apps/data/bulk-import-export/) — les
  mêmes opérations via l’API, pour les apps et les scripts.
- [Déplacer des domaines avec des bundles](/fr/build/model/bundles/) — pour les
  auteurs : l’import et l’export de bundles en détail.
