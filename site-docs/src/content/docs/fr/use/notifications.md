---
type: how-to
title: Notifications
description: Lisez et traitez vos notifications, téléchargez les exports terminés, réglez les notifications par e-mail et désactivez la cloche au besoin.
audience: [user]
features: [FE-09, AUT-06]
sidebar:
  order: 4
verified_at: f1881aa
---

Une personne vous mentionne sur un ticket, un export se termine ou une
automatisation signale un enregistrement. Facet vous informe dans l’app
avec la cloche de la barre supérieure. La cloche indique le nombre de
notifications non lues. Le panneau associé contient la liste.

![Cloche dans la barre supérieure : sa sélection ouvre le panneau de notifications.](/screens/use/notifications-1.png)

## Lire vos notifications

Sélectionnez la cloche. Le panneau s’ouvre en dessous, du plus récent au plus
ancien. Une notification non lue porte un point et un titre en gras. La cloche
conserve son compteur tant qu’une ligne non lue subsiste.

Sélectionnez une ligne. Le panneau se ferme, marque la notification comme lue et
ouvre l’enregistrement concerné.

Une notification créée par une app affiche le nom de celle-ci à côté du titre.
Celles de Facet — une mention ou un export terminé — n’affichent pas de nom. Ce nom
correspond à l’app dans laquelle vous vous êtes connecté ou à celle dont la clé a agi
en votre nom.

Le panneau affiche une page de notifications. Sélectionnez **Charger plus** en
bas pour afficher la page suivante et **Tout marquer comme lu** en haut pour les
marquer toutes comme lues.

## Exécuter une action depuis une notification

Une notification peut porter des boutons — par exemple **Approve** ou
**Reopen**. Le bouton exécute une action nommée sur l’enregistrement avec votre
rôle. Les mêmes vérifications que sur la page de l’enregistrement s’appliquent.
Certaines actions demandent d’abord une confirmation.

:::caution
La première action exécutée désactive tous les boutons d’action de cette ligne.
La ligne affiche alors **Action effectuée**.
:::

Une notification d’export porte un bouton **Télécharger**. Sélectionnez-le pour
enregistrer le fichier. Sur ces lignes, la sélection de la ligne télécharge
aussi le fichier au lieu d’ouvrir un enregistrement.

## Choisir comment les notifications vous parviennent

1. Ouvrez **Mes paramètres** depuis le menu du compte, en bas de la barre
   latérale.
2. Dans le chapitre **Notifications**, réglez **Notifications dans l’application**
   et **E-mails de notification**.

Le réglage **Notifications dans l’application** contrôle la cloche et son badge.
Désactivez-le pour limiter les interruptions : la cloche est masquée et le badge
cesse de compter. Aucune notification n’est perdue : celles envoyées pendant la
désactivation apparaîtront à la réactivation.

Le réglage **E-mails de notification** est indépendant : vous pouvez conserver la
cloche tout en limitant les e-mails, ou l’inverse :

| Choix | Ce que vous recevez |
|---|---|
| **Résumé horaire** (par défaut) | Un e-mail par heure avec ce que vous n’avez pas encore lu. |
| **Chaque notification** | Un e-mail pour chaque notification. |
| **Désactivés** | Aucun e-mail de notification. |

Un e-mail contient un lien vers l’enregistrement, jamais vers une action : ouvrez
l’enregistrement pour agir. Si vous lisez une notification dans l’app
avant l’envoi de l’e-mail, aucun e-mail n’est envoyé pour elle. Votre
administrateur peut désactiver les e-mails de notification pour toute
l’instance.

## Ce qui envoie une notification

| Ce qui arrive | Ce que vous recevez |
|---|---|
| Une personne vous mentionne dans un commentaire ou un champ de texte long | Une notification qui ouvre l’enregistrement contenant le texte. Une modification qui vous ajoute envoie aussi une notification ; une mention conservée lors d’une modification n’en envoie pas |
| Un export ou un import se termine | Une notification avec le fichier, prêt au téléchargement |
| Une automatisation en envoie une | Ce que l’automatisation envoie, au sujet de l’enregistrement qui a changé |

Les automatisations sont de petits scripts que l’auteur du domaine attache à un
type d’enregistrement. Elles s’exécutent quand des enregistrements changent ou
selon un calendrier. Elles peuvent notamment envoyer une notification. L’auteur
décide du contenu et du moment d’envoi. Contactez-le ou votre administrateur si
une automatisation envoie trop de notifications.

## Dépannage

### Aucune notification n’arrive

Vérifiez d’abord votre propre interrupteur : **Mes paramètres** →
**Notifications** → **Notifications dans l’application**. S’il est désactivé, la
cloche est masquée. Vérifiez ensuite la source. Une mention est envoyée
uniquement si une personne cite votre `@name` dans un champ de texte d’un
enregistrement que vous pouvez ouvrir. Une notification d’export est envoyée
uniquement si vous avez lancé cet export. Si un collègue indique vous avoir
mentionné sans que rien n’arrive, demandez à votre administrateur de vérifier
l’automatisation.

### Aucun e-mail de notification n’arrive

Vérifiez le choix **E-mails de notification** dans **Mes paramètres** →
**Notifications** ; il peut être **Désactivés**. Si les e-mails sont activés,
votre compte doit être actif et avoir une adresse e-mail. Votre administrateur
doit aussi avoir activé les e-mails de notification pour l’instance. Une
notification déjà lue dans l’app ne donne lieu à aucun e-mail.

### Le compteur de notifications non lues semble obsolète

L’espace de travail actualise le compteur environ une fois par minute. Les mises
à jour en direct vous parviennent pendant que la page est ouverte. Si le compteur
semble faux, attendez une minute ou rechargez la page.

### Tous les boutons d’action sont désactivés

Une action a déjà été exécutée sur cette notification ; la ligne affiche **Action
effectuée**. Une notification exécute une seule action. Si vous avez besoin de
l’action à nouveau, ouvrez l’enregistrement et exécutez-la là.

### Une action échoue

Votre rôle ne permet pas cette action sur cet enregistrement. Les notifications
ne permettent pas de contourner vos droits. Demandez à votre administrateur de
vous accorder le droit ou à un collègue qui le détient d’exécuter l’action.

## Voir aussi

- [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/) —
  origine des mentions dans les commentaires.
- [Importer et exporter des données](/fr/use/documents/import-export/) — exports
  disponibles au téléchargement.
- [Vos paramètres et clés API](/fr/use/account/) — réglages des notifications
  dans l’app et par e-mail.
- [Notifications et mentions (pour les auteurs)](/fr/build/model/automation/notifications/) —
  envoi de notifications par l’auteur du domaine.
