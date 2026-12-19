---
type: tutorial
title: Visite de l’espace de travail
description: "Parcourez l’écran de haut en bas : barre latérale, listes, document, recherche, assistant, notifications et menu du compte."
audience: [user]
features: [FE-19, FE-02, FE-07]
sidebar:
  order: 1
verified_at: eee55a2
---

Vous avez un compte Facet et l’adresse de l’espace de travail de votre
organisation. Cette page présente l’écran de haut en bas. Chaque étape est
illustrée par une capture d’écran pour faciliter la comparaison. Après la
visite, vous savez où trouver vos enregistrements et chaque action quotidienne.

Les exemples utilisent Brightwater Rentals, une entreprise fictive de location
d’équipements pour événements. La documentation utilise cette entreprise dans
tous ses exemples. Nadia gère l’entreprise, Tom vend et Lucía dirige l’entrepôt.

## Si la visite de bienvenue apparaît

Quand une organisation démarre Facet, le premier compte administrateur voit une
courte présentation à sa première connexion. Elle contient sept cartes. Elles
présentent l’utilité de Facet, la notion de **domaine**, la création
d’enregistrements sans code, les droits de lecture et de modification,
l’historique des changements et les connexions aux autres outils. La dernière
carte renvoie au premier domaine.

![Première carte de la visite de bienvenue, « Une couche de gouvernance », avec le bouton Suivant.](/screens/build/run-facet-2.png)

Les autres utilisateurs ne voient pas cette fenêtre. Si elle s’ouvre pour vous,
votre compte possède le rôle administrateur. Sélectionnez **Suivant** pour lire
les cartes ou **Terminé** pour fermer la visite. La case **Ne plus afficher**
empêche sa réapparition. Vous pouvez la rouvrir dans **Mes paramètres**, sous
**Visite de bienvenue**.

## La page d’accueil

Connectez-vous : Facet ouvre la page d’accueil. Facet vous accueille par votre
prénom et indique le rôle avec lequel vous travaillez. Les éléments ci-dessous
répondent à une seule question : que pouvez-vous ouvrir ?

![Page d’accueil de Nadia : salutation « Bonjour Nadia, connecté en tant que Manager », liens vers les surfaces clés et cartes des apps, brouillons et domaines.](/screens/use/first-day-tour-1.png)

De haut en bas :

| Élément | Ce que vous voyez |
| --- | --- |
| Salutation | Votre prénom et votre rôle, par exemple *Manager*. |
| Surfaces clés | Des raccourcis vers les zones autorisées par votre rôle, comme **Builder**. Les liens non autorisés restent masqués. |
| Applications | Une carte par app exploitée par votre organisation. La section est masquée quand il n’y en a aucune. |
| Brouillons en cours | Les domaines encore en cours de création par votre équipe, avec une coche quand ils sont prêts à publier. |
| Domaines | Une carte par domaine que vous pouvez lire. Sélectionnez une carte pour ouvrir le tableau de bord du domaine. |

Un domaine couvre un secteur d’activité — pour Brightwater, *Equipment*,
*Clients* et *Rentals*. Votre rôle détermine les domaines visibles. Si votre
compte ne peut lire aucun domaine, la page affiche la carte **Aucun domaine
disponible** et vous demande de contacter votre administrateur.

## La barre latérale

Le panneau sombre de gauche reste visible sur chaque page. Il indique le
domaine actif et ses types d’enregistrement.

![Espace de travail de Lucía : la barre latérale montre le domaine Equipment, les types Item, Category et MaintenanceTicket avec leur nombre d’enregistrements, et son compte en bas.](/screens/use/first-day-tour-2.png)

De haut en bas :

- **Le logo.** Sélectionnez-le pour revenir à la page d’accueil depuis
  n’importe quelle page.
- **Le sélecteur de domaine.** Il affiche le domaine actif avec sa pastille de
  couleur. Sélectionnez-le pour choisir un autre domaine ; la page affiche
  alors le tableau de bord de ce domaine.
- **Les types d’enregistrement.** Chaque ligne porte une icône, le nom du type
  et le nombre de ses enregistrements. Sélectionnez une ligne pour ouvrir sa
  liste. Le contrôle d’épinglage garde vos types les plus utilisés en haut.
- **Configurer**, pour les rôles qui gèrent l’espace de travail. La plupart
  des utilisateurs ne voient pas cette ligne.
- **Votre compte**, en bas — la dernière étape de cette visite.

Un champ de recherche compact au-dessus de la liste recherche les types
d’enregistrement par nom dans le domaine actif.

## Une liste

Sélectionnez un type d’enregistrement pour ouvrir sa liste. Une liste présente
les enregistrements d’un type. L’auteur du domaine choisit sa présentation :
tableau, cartes kanban ou calendrier.

![Liste Booking de Tom : barre d’outils en haut, tableau des réservations et barre latérale à gauche.](/screens/use/first-day-tour-3.png)

La barre d’outils regroupe les actions quotidiennes : un bouton **Nouveau** pour
créer un enregistrement, la recherche dans cette liste et **Exporter** ou
**Importer** si votre rôle les autorise. Sélectionnez une ligne pour afficher un
aperçu de l’enregistrement sans quitter la liste.

Les listes, les filtres et les vues enregistrées ont leur propre page :
[Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/).

## Un document

Sélectionnez une ligne pour ouvrir l’enregistrement sur sa propre page. Un
enregistrement est un **document** — une réservation, un article ou un client.

![Réservation BK-2026-0001 de Tom : en-tête avec la pastille de version et les boutons d’action, les champs sous celui-ci et le panneau de commentaires à droite.](/screens/use/first-day-tour-4.png)

L’en-tête regroupe les actions principales :

- **Partager** copie l’adresse de la page pour l’envoyer à un collègue.
- **Historique** affiche toutes les modifications enregistrées pour ce document.
- **Modifier** ouvre le formulaire de modification des champs. Ce bouton
  n’apparaît que si votre rôle peut modifier les enregistrements de ce type.
- **Actions** regroupe les actions en un clic du type d’enregistrement, comme
  confirmer une réservation. L’action **Supprimer** demande une confirmation.

La page affiche les champs organisés par l’auteur du domaine. Un type
d’enregistrement sans page personnalisée affiche une liste simple avec le
libellé et la valeur de chaque champ sur une ligne.

## Recherche

Le champ de recherche se trouve en haut à droite de chaque page. Sélectionnez-le
ou appuyez sur `Ctrl+K` (`⌘K` sur Mac) pour ouvrir la **palette de commandes**.
Elle recherche des enregistrements dans tous vos domaines et permet d’ouvrir
directement des pages et d’exécuter des actions.

![Barre supérieure avec le champ de recherche mis en évidence.](/screens/use/first-day-tour-5.png)

La palette ne propose jamais une page que votre rôle ne peut pas ouvrir.
Saisissez une partie d’un nom et sélectionnez l’enregistrement pour ouvrir sa
page. Voir [Recherche et palette de commandes](/fr/use/finding/search/).

## L’assistant

L’icône en forme d’étincelles près de la recherche ouvre l’assistant. Cette
fenêtre de discussion répond à vos questions sur vos données et les modifie à
votre demande.

![Barre supérieure avec la commande de l’assistant mise en évidence.](/screens/use/first-day-tour-6.png)

Trois points à connaître dès le premier jour :

- L’assistant utilise **votre** rôle. Il voit uniquement ce que vous voyez et
  modifie uniquement ce que vous pouvez modifier.
- Votre organisation active ou désactive l’assistant. Si votre rôle n’y donne
  pas accès, la commande reste masquée.
- Si la fenêtre affiche « Ce projet n’a pas d’assistant IA configuré », un
  administrateur n’a pas encore connecté de modèle de langage.

L’assistant conserve toutes les conversations. Vous pouvez donc reprendre celles
de la veille. Formulez vos demandes avec vos propres mots — « Quelles
réservations arrivent la semaine prochaine ? », « Marquez la réservation
BK-2026-0003 comme retournée ».

## Les notifications

La cloche en haut à droite rassemble vos notifications : une mention dans un
commentaire, un export terminé ou un événement envoyé par votre organisation.

![Barre supérieure avec la cloche de notifications mise en évidence et son badge de non-lues.](/screens/use/first-day-tour-7.png)

Un badge indique le nombre de notifications non lues. Sélectionnez la cloche
pour ouvrir le panneau, puis une entrée pour ouvrir l’enregistrement associé.
Lorsque toutes les notifications sont lues, le panneau affiche « Vous êtes à
jour ».

## Le menu du compte

Votre compte apparaît en bas de la barre latérale avec vos initiales, votre nom
et votre rôle actif.

![Bas de la barre latérale avec le compte de Lucía mis en évidence : son nom et le rôle Warehouse.](/screens/use/first-day-tour-8.png)

Sélectionnez votre nom pour ouvrir le menu :

- **Mes paramètres** — votre langue, votre fuseau horaire et vos préférences de
  notification.
- **Clés API** et **Webhooks**, si votre rôle les autorise.
- **Changer de rôle**, si votre compte possède au moins deux rôles.
- **Déconnexion**.

Le menu affiche uniquement les entrées autorisées par votre rôle. Voir
[Vos paramètres et clés API](/fr/use/account/).

## Dépannage

### Mon collègue voit un domaine ou un type que je ne vois pas

Votre rôle détermine les fonctions et les données accessibles. Facet masque les
éléments non autorisés dans les listes, la recherche et l’assistant. Demandez à
votre administrateur de vérifier votre rôle. Voir
[Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

### La commande de l’assistant est absente

Votre rôle ne donne pas accès à l’assistant. Un administrateur peut l’ajouter à
votre rôle.

### L’assistant indique qu’aucun assistant IA n’est configuré

Votre organisation n’a pas connecté de modèle de langage. Un administrateur en
ajoute un dans **Paramètres système**. Votre compte est correctement configuré.

### Un compteur d’enregistrements affiche un tiret au lieu d’un nombre

Le compteur n’est pas encore chargé ou votre rôle ne peut pas compter ce type
d’enregistrement. Le nombre remplace le tiret lorsque les données arrivent. S’il
reste affiché, demandez à votre administrateur.

### L’enregistrement ouvert hier a disparu du tableau de bord

Les pastilles **Consultés récemment** sont stockées dans votre navigateur. Elles
sont propres à ce navigateur et l’effacement de son historique les supprime
aussi. L’enregistrement n’est pas perdu : retrouvez-le par la recherche ou sa
liste.

## Voir aussi

- [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) — mots de passe,
  MFA et déconnexion.
- [Le tableau de bord](/fr/use/first-day/dashboard/) — présentation détaillée
  des pages d’accueil et de domaine.
- [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) —
  listes et leurs vues.
- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — page
  d’enregistrement et formulaire de modification.
- [Vos paramètres et clés API](/fr/use/account/) — options du menu du compte.
