---
type: how-to
title: Notifications
description: Lisez vos notifications depuis la cloche de la barre supérieure, agissez dessus, téléchargez les exports terminés, choisissez comment les e-mails de notification vous parviennent, et coupez la cloche au besoin.
audience: [user]
features: [FE-09, AUT-06]
sidebar:
  order: 4
verified_at: eee55a2
---

Une personne vous mentionne sur un ticket, un export se termine, une
automatisation signale un enregistrement. Facet vous prévient dans
l’application, sur la cloche de la barre supérieure. La cloche affiche le
nombre de notifications que vous n’avez pas lues, et le panneau derrière
elle contient la liste.

![The bell in the top bar — selecting it opens the notification panel.](/screens/use/notifications-1.png)

## Lire vos notifications

Sélectionnez la cloche. Le panneau s’ouvre en dessous, du plus récent au
plus ancien. Une notification non lue porte un point et un titre en gras ;
la cloche conserve son compteur tant qu’une ligne non lue subsiste.

Sélectionnez une ligne. Le panneau se ferme, marque la notification comme
lue, et ouvre l’enregistrement concerné.

Le panneau affiche une page de notifications. Sélectionnez **Charger plus**
en bas pour la page suivante, et **Tout marquer comme lu** en haut quand
vous voulez repartir de zéro.

## Lancer une action depuis une notification

Une notification peut porter des boutons — par exemple **Approuver** ou
**Réouvrir**. Le bouton exécute une action nommée sur l’enregistrement, sous
votre propre rôle : les mêmes contrôles s’appliquent que sur la page de
l’enregistrement elle-même. Certaines actions demandent d’abord une
confirmation.

:::caution
La première action que vous exécutez désactive tous les boutons d’action de
cette ligne. La ligne affiche alors **Action effectuée**.
:::

Une notification d’export porte plutôt un bouton **Télécharger**.
Sélectionnez-le pour enregistrer le fichier — sur ces lignes, sélectionner
la ligne elle-même télécharge aussi, au lieu d’ouvrir un enregistrement.

## Choisir comment les notifications vous parviennent

1. Ouvrez **Mes paramètres** depuis le menu du compte, en bas de la barre
   latérale.
2. Dans le chapitre **Notifications**, réglez **Notifications dans
   l’application** et **E-mails de notification**.

**Notifications dans l’application** contrôle la cloche et son badge.
Coupez-la quand vous voulez du calme : la cloche disparaît et le badge cesse
de compter. Rien ne se perd — les notifications envoyées pendant que la
cloche est coupée apparaissent quand vous la rallumez.

**E-mails de notification** est un choix distinct : vous pouvez garder la
cloche et calmer la boîte de réception, ou l’inverse :

| Choix | Ce que vous recevez |
|---|---|
| **Résumé horaire** (par défaut) | Un e-mail par heure avec ce que vous n’avez pas encore lu. |
| **Chaque notification** | Un e-mail pour chaque notification. |
| **Désactivés** | Aucun e-mail de notification. |

Un e-mail renvoie vers l’enregistrement, jamais vers un bouton : ouvrez
l’enregistrement et agissez là. Une notification que vous lisez dans
l’application avant l’envoi de son e-mail n’est pas envoyée. Votre
administrateur peut couper les e-mails de notification pour toute
l’instance.

## Ce qui envoie une notification

| Ce qui arrive | Ce que vous recevez |
|---|---|
| Une personne vous mentionne dans un commentaire | Une notification qui ouvre l’enregistrement portant le commentaire. Une modification qui vous ajoute vous notifie aussi ; conserver une mention au fil d’une modification reste silencieux |
| Un export ou un import se termine | Une notification avec le fichier, prêt au téléchargement |
| Une automatisation en envoie une | Ce que l’automatisation envoie, au sujet de l’enregistrement qui a changé |

Les automatisations sont de petits scripts que l’auteur du domaine attache à
un type d’enregistrement. Elles s’exécutent quand des enregistrements
changent ou selon un calendrier, et l’une des choses qu’elles peuvent faire
est d’envoyer une notification. Ce qui arrive, et quand, relève de la
décision de l’auteur — adressez-vous à lui, ou à votre administrateur, quand
une automatisation fait trop de bruit.

## Dépannage

### Aucune notification n’arrive

Vérifiez d’abord votre propre interrupteur : **Mes paramètres** →
**Notifications** → **Notifications dans l’application**. Quand il est
coupé, la cloche est cachée. Vérifiez ensuite la source. Vous recevez une
mention seulement quand une personne vous mentionne dans un commentaire, et
une notification d’export seulement quand vous avez lancé cet export. Si un
collègue dit vous avoir mentionné et que rien n’est arrivé, demandez à votre
administrateur de vérifier l’automatisation.

### Aucun e-mail de notification n’arrive

Vérifiez le choix **E-mails de notification** dans **Mes paramètres** →
**Notifications** ; il peut être **Désactivés**. S’il est activé, votre
compte doit avoir un statut actif et une adresse e-mail, et votre
administrateur doit avoir laissé les e-mails de notification activés pour
l’instance. Une notification que vous avez déjà lue dans l’application n’est
pas envoyée.

### Le compteur de non-lues semble faux

L’espace de travail rafraîchit le compteur environ une fois par minute, et
les mises à jour en direct vous parviennent pendant que la page est ouverte.
Si le compteur paraît faux, attendez une minute ou rechargez la page.

### Tous les boutons d’action sont désactivés

Une action a déjà été exécutée sur cette notification — la ligne affiche
**Action effectuée**. Une notification exécute une seule action. Si vous
avez besoin de l’action à nouveau, ouvrez l’enregistrement et exécutez-la
là.

### Une action échoue

Votre rôle ne permet pas cette action sur cet enregistrement. Les
notifications ne sont pas un moyen de contourner vos droits — demandez le
droit à votre administrateur, ou demandez à un collègue qui le détient
d’exécuter l’action.

## Voir aussi

- [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/) —
  d’où viennent les mentions dans les commentaires.
- [Importer et exporter des données](/fr/use/documents/import-export/) — les
  exports qui arrivent en notifications de téléchargement.
- [Vos réglages et clés API](/fr/use/account/) — les interrupteurs des
  notifications dans l’application et par e-mail.
- [Notifications et mentions (pour les auteurs)](/fr/build/model/automation/notifications/) —
  comment l’auteur du domaine envoie des notifications.
