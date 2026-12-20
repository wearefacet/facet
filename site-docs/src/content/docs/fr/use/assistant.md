---
type: how-to
title: Interroger l’assistant
description: Ouvrez la discussion avec l’assistant, posez des questions en langage courant et laissez-le modifier vos enregistrements avec votre rôle.
audience: [user]
features: [FE-22, AI-01, AI-10, AI-11]
sidebar:
  order: 5
verified_at: 4c53b76d
---

Vous savez ce dont vous avez besoin — « quelles tentes sont libres en juin » — et
vous préférez poser une question plutôt que parcourir les listes. L’**assistant**
est une fenêtre de discussion qui travaille avec vos enregistrements : il les
trouve, les modifie et vous ouvre la page utile. Il utilise votre rôle. Il ne voit
rien de plus que vous et ne fait rien de plus que vous.

## Avant de commencer

- [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) — une session
  connectée ouvre l’assistant avec vos droits.

![Bouton Assistant dans la barre supérieure : sa sélection ouvre la fenêtre de discussion.](/screens/use/assistant-1.png)

## Ouvrir l’assistant

Utilisez l’une de ces méthodes :

- Sélectionnez le bouton **Assistant** dans la barre supérieure.
- Appuyez sur `Ctrl+I` (`Cmd+I` sur Mac).
- Ouvrez la palette de commandes (`Ctrl+K`) et sélectionnez **Ouvrir ou fermer
  l’assistant**.

La discussion s’ouvre dans une fenêtre flottante. Déplacez-la, redimensionnez-la,
repliez-la ou agrandissez-la. Elle reste ouverte pendant votre navigation. Vous
pouvez la garder près de votre travail et poser vos questions au fur et à mesure.
Votre organisation peut renommer l’assistant ; le fonctionnement reste
identique.

Si le bouton **Assistant** est absent, votre rôle ne donne pas accès à
l’assistant. Demandez à votre administrateur de l’activer.

## Que demander

Saisissez votre message dans la zone prévue — son texte d’attente est « Interrogez
vos documents… » — et appuyez sur `Enter` pour envoyer. Maintenez `Shift` et
appuyez sur `Enter` pour ajouter une ligne.

Exemples de questions :

- « Trouvez les entreprises dont le statut est lead. »
- « Quelles tentes sont libres le 14 juin ? »
- « Calculez la somme du chiffre d’affaires annuel de ces entreprises. »
- « Passez le statut de Maison Lumière à active. »
- « Ouvrez la réservation BK-2026-0001. »

L’assistant répond dans la langue de votre espace de travail. Vous pouvez lui
demander de répondre dans une autre langue.

## Suivre la réponse

La réponse s’affiche pendant le travail de l’assistant. Un bloc **Réflexion**
montre ses vérifications et se replie quand la réponse commence. Les résultats
apparaissent sous forme de cartes d’enregistrement, de lignes compactes ou de
tuiles numériques. Lorsque l’assistant ouvre une page, l’espace de travail
l’affiche immédiatement.

Pendant la génération de la réponse, le bouton d’envoi devient **Arrêter**.
Sélectionnez-le pour annuler : le texte écrit jusque-là reste affiché avec la
mention *Annulé*. Si vous fermez la fenêtre pendant le travail, la réponse
continue et se termine. Rouvrez la discussion pour la retrouver.

## Conserver vos conversations

Le panneau de gauche liste vos conversations. Sélectionnez-en une pour la
continuer, sélectionnez **+ Nouvelle** pour en démarrer une autre et utilisez
l’interrupteur dans l’en-tête du panneau pour voir les conversations archivées.
Chaque réponse terminée comporte un bouton de copie.

Chaque conversation porte un titre. L’assistant le déduit de votre premier
message. La commande de renommage du panneau vous permet de choisir un nom ; un
nom vide rétablit le titre automatique avec le message suivant.

L’écran d’accueil — visible avant le premier message d’une nouvelle discussion —
liste les cinq conversations les plus récentes de la page active, de la plus
récente à la plus ancienne. Sélectionnez-en une pour reprendre le fil. Les mêmes
règles s’appliquent au panneau latéral ; les deux emplacements affichent donc les
mêmes conversations.

## Actions possibles avec votre rôle

L’assistant peut :

- trouver et lire des enregistrements dans un seul domaine ou dans tous les
  domaines ;
- montrer des enregistrements sous forme de cartes dans la discussion ;
- créer, modifier et supprimer des enregistrements — une suppression envoie
  l’enregistrement à la corbeille ;
- exécuter les actions nommées définies par l’auteur de votre domaine ;
- compter, calculer des sommes et des moyennes, et trouver les valeurs minimale
  et maximale ;
- ouvrir des pages dans l’espace de travail ;
- lire l’historique d’un enregistrement et vous dire ce qui a changé.

Toutes ces actions utilisent **votre compte et le rôle de votre session** :

- L’assistant ne voit que ce que votre rôle peut voir. Un champ que votre rôle ne
  peut pas lire reste invisible ; un enregistrement non autorisé reste hors de
  portée.
- Après un changement de rôle, le message suivant utilise le nouveau rôle.
- Chaque modification est enregistrée dans l’historique de l’enregistrement à
  votre nom. Cet historique est le même que celui de vos modifications manuelles ;
  il indique que l’assistant est à l’origine de l’action.
- Si l’assistant refuse une action, votre rôle ne l’autorise pas. Une nouvelle
  demande ne change pas la réponse. Contactez votre administrateur ou effectuez
  l’action vous-même si vos droits le permettent.

Cette règle s’applique à tous les accès à Facet. Voir
[L’assistant : une IA avec vos droits](/fr/discover/how-it-works/assistant/) pour
une explication simple.

## Où s’affiche la limite d’utilisation

Quand votre compte dispose d’un budget, une barre au-dessus de la zone de message
indique la part consommée : « 62 % du budget sur 30 jours utilisé ». Sans budget,
aucune barre ne s’affiche. La période est glissante : l’utilisation de plus de 30
jours n’est plus comptabilisée.

Quand le budget est épuisé, l’assistant cesse d’accepter de nouveaux messages :

> Vous avez utilisé la totalité de votre budget de jetons d’assistant pour cette
> fenêtre de 30 jours. Demandez à un administrateur d’augmenter le budget, ou
> attendez que l’ancienne consommation sorte de la fenêtre.

## Dépannage

### Le bouton **Assistant** est absent

Votre rôle ne donne pas accès à l’assistant. Demandez à votre administrateur de
l’activer. Les écrans **Configurer** ne proposent pas non plus de discussion. Ce
comportement est normal.

### L’assistant refuse une action

Le refus est définitif : votre rôle ne l’autorise pas. Contactez votre
administrateur ou effectuez l’action vous-même si vous le pouvez.

### Le message indique que le budget est épuisé

Attendez que l’ancienne consommation sorte de la fenêtre de 30 jours ou demandez
à votre administrateur d’augmenter le budget.

### La réponse s’est arrêtée en chemin

La connexion a peut-être été coupée, mais le travail continue. Rouvrez la
discussion : elle affiche la réponse terminée. Vous ne pouvez pas envoyer le
message suivant tant que la réponse en cours n’est pas terminée.

### Une ligne d’erreur apparaît

Par exemple : « Le tour a échoué. » Lisez le message et renvoyez la demande. Si
chaque tentative échoue, contactez votre administrateur.

## Voir aussi

- [L’assistant : une IA avec vos droits](/fr/discover/how-it-works/assistant/) —
  règles qui limitent l’assistant à votre rôle.
- [Historique et retour arrière](/fr/use/documents/history-undo/) — emplacement
  des modifications de l’assistant.
- [Recherche et palette de commandes](/fr/use/finding/search/) — ouverture de
  l’assistant depuis la palette.
- [Raccourcis clavier](/fr/use/finding/keyboard-shortcuts/) — raccourci `Ctrl+I`
  et tous les autres.
- [Connecter un agent IA](/fr/build/first-hour/connect-an-agent/) — accès
  contrôlé pour un agent externe.
