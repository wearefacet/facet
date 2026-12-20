---
type: how-to
title: Vos paramètres et clés API
description: Réglez votre fuseau horaire et votre langue, connectez un agent IA, gérez les clés API qui agissent en votre nom et déconnectez des appareils.
audience: [user]
features: [FE-17, PLT-17, IAM-09, IAM-11]
sidebar:
  order: 6
verified_at: eee55a2
---

Les dates de vos réservations s’affichent dans le mauvais fuseau horaire ou un
outil de génération de rapports a besoin de son propre accès à Facet. Les pages
de paramètres corrigent le fuseau et autorisent cet accès. Elles rassemblent vos
préférences personnelles, les clés qui permettent à une machine d’agir en votre
nom et la liste des appareils connectés avec votre compte. Tous ces éléments sont
propres à votre compte. Chaque personne garde ses propres réglages.

## Avant de commencer

- [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) — une session
  connectée est nécessaire pour accéder aux paramètres.

![Page de paramètres : sections Général, Notifications, Points de terminaison MCP et Sessions actives dans le menu de gauche.](/screens/use/account-1.png)

## Ouvrir vos paramètres

Sélectionnez votre nom en bas de la barre latérale. Le menu s’ouvre :

- **Mes paramètres** — page présentée dans cet article.
- **Clés API** — accès machine, traité plus bas.
- **Webhooks** — envoi d’un message à un autre système quand des enregistrements
  changent.
- **Changer de rôle** — visible si vous possédez au moins deux rôles.
- **Déconnexion**.

Sur la page de paramètres, les chapitres se trouvent à gauche : **Général**,
**Notifications**, **Points de terminaison MCP** et **Sessions actives**. Les
comptes avec le rôle administrateur intégré voient aussi **Visite de bienvenue**.
Chaque modification est enregistrée immédiatement ; le champ affiche brièvement
**Enregistré**.

Votre administrateur gère votre nom et votre adresse e-mail. Ces informations ne
figurent pas sur cette page. Le mot de passe suit la même règle : vous ne le
changez que lorsqu’un administrateur vous attribue un mot de passe temporaire et
que Facet vous le demande à la connexion. Voir
[Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/).

## Définir votre fuseau horaire

Dans **Général**, ouvrez **Fuseau horaire** et choisissez une option :

- **Automatique** — Facet utilise le fuseau de l’appareil depuis lequel vous vous
  connectez.
- **Valeur par défaut du serveur** — Facet utilise la valeur par défaut de cette
  installation Facet.
- Une zone nommée de la liste, par exemple `Europe/Paris`.

La ligne **Heure actuelle**, juste en dessous, donne un aperçu de votre choix.
Facet affiche toutes les dates et heures de l’app dans ce fuseau. Le
choix ne s’applique qu’à vous : un collègue dans un autre bureau voit le sien.

## Définir votre langue

Dans **Général**, ouvrez **Langue** et choisissez **English**, **Français** ou
**Valeur par défaut du serveur**. La page se recharge dans la nouvelle langue.

## Copier un endpoint MCP

Dans **Points de terminaison MCP**, Facet liste une adresse pour chaque rôle que
vous possédez. Un agent IA — un programme d’assistance comme Claude Desktop — se
connecte à Facet par cette adresse. Il agit ensuite avec ce rôle et les mêmes
droits que vous. Lors de la première connexion, l’agent se connecte dans une
fenêtre de navigateur. Sélectionnez **Copier** pour copier l’adresse. Si aucun de
vos rôles n’expose d’endpoint, la page l’indique.

## Vos clés API

Une clé API permet à un programme — script, outil de génération de rapports ou
intégration — d’appeler l’interface de Facet comme vous, avec un rôle que vous
choisissez. Le programme peut effectuer toutes les actions autorisées par ce
rôle, et rien de plus. Toute personne qui détient la clé agit comme vous :
traitez-la comme un mot de passe. Collez-la directement dans le programme, ne
l’envoyez jamais par messagerie ou e-mail et révoquez-la une fois le travail
terminé. Votre administrateur définit les droits des rôles ; voir
[Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

![Page Clés API : liste des clés avec nom, rôle, dernière utilisation et statut.](/screens/use/account-2.png)

**Créer une clé**

1. Ouvrez le menu du compte et sélectionnez **Clés API**.
2. Sélectionnez **Créer une clé**.
3. Dans **Nom**, saisissez un libellé. Vous seul le voyez — jusqu’à 100
   caractères.
4. Dans **Rôle**, choisissez l’un de vos rôles attribués. La clé ne peut faire
   que ce que ce rôle permet.
5. Dans **Expire le**, choisissez une date ou laissez le champ vide pour une clé
   qui n’expire jamais.
6. Sélectionnez **Créer une clé**. Facet affiche la clé complète une seule fois ;
   sélectionnez **Copier** et conservez-la dans un endroit sûr.

:::caution
La clé complète s’affiche une seule fois et ne peut pas être récupérée ensuite.
Si vous la perdez, créez une nouvelle clé.
:::

**Révoquer une clé**

1. Dans la liste des clés, sélectionnez **Révoquer** sur la ligne de la clé.
2. Confirmez avec **Révoquer la clé**. Les programmes qui utilisent la clé
   cessent de fonctionner immédiatement. Cette action est irréversible.

La ligne reste dans la liste avec le badge **Révoquée**. Chaque ligne montre le
nom de la clé, son préfixe court, le rôle, **Dernière utilisation**, **Expire le**
et un statut : **Active**, **Expirée** ou **Révoquée**. La mention **Jamais**
indique une clé sans expiration.

Une clé cesse aussi de fonctionner quand elle expire, quand vous perdez le rôle
avec lequel elle agit ou quand votre compte est désactivé. La clé complète
commence toujours par `fct_`. Les pages suivantes expliquent comment un programme
la transmet :

- [Clés API (admin)](/fr/admin/apps-access/api-keys/) — fonctionnement des clés
  pour la personne qui gère les accès.
- [Apps backend et comptes de service](/fr/build/apps/connect/backend-apps/) —
  méthode d’identité machine utilisée par les développeurs.

## Déconnecter un appareil

Dans **Sessions actives**, Facet liste les appareils et apps connectés avec votre
compte. Chaque ligne montre l’appareil ou l’app, l’adresse réseau, le rôle
utilisé par la session et les horodatages **Créé** et **Dernière utilisation**.
Facet nomme l’appareil à partir de son User-Agent de navigateur — par exemple
**Ordinateur sur Linux** ou **Mobile Android Samsung**. Survolez le nom pour voir
le User-Agent brut. Une session sans détails d’appareil affiche **Appareil
inconnu**.

**Déconnecter un appareil.** Sélectionnez **Révoquer** sur sa ligne et confirmez
avec **Révoquer la session**. L’appareil se déconnecte à son prochain
rafraîchissement.

**Déconnecter tous les autres appareils.** Sélectionnez **Révoquer les autres
sessions** et confirmez avec **Révoquer les autres**. Votre session actuelle
reste connectée et Facet indique le nombre de sessions révoquées.

Facet n’interrompt pas une action en cours : une connexion déjà ouverte continue
de fonctionner pendant quelques minutes. L’appareil doit ensuite se reconnecter.

## Dépannage

### L’entrée **Clés API** est absente du menu du compte

Votre rôle actif ne permet pas l’accès API. Ouvrez le menu du compte et
sélectionnez **Changer de rôle**, ou demandez à votre administrateur d’autoriser
l’accès API sur l’un de vos rôles.

### Vous ne pouvez pas créer de clé

Vérifiez le formulaire. Le rôle doit être l’un de vos rôles attribués et permettre
l’accès API. La date d’expiration doit être dans le futur.

### Une clé a cessé de fonctionner

Ouvrez **Clés API** et vérifiez le statut. Les clés **Révoquée** et **Expirée** ne
fonctionnent plus ; créez une nouvelle clé. Si le statut est **Active**, demandez
à votre administrateur si le rôle permet toujours l’accès API.

### Un appareil fonctionne encore un moment après la révocation

Une connexion déjà ouverte continue de fonctionner jusqu’à sa fin ; quelques
minutes par défaut. Ensuite, l’appareil doit se reconnecter.

## Voir aussi

- [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) — connexion,
  configuration du second facteur et changement de mot de passe.
- [Notifications](/fr/use/notifications/) — effet de l’interrupteur de
  notifications dans l’app.
- [Connecter un agent IA](/fr/build/first-hour/connect-an-agent/) — utilisation
  d’un endpoint MCP.
- [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/) — droits d’un
  rôle pour vous et vos clés.
- [Sécurité et gouvernance](/fr/discover/security/)
- [Clés des paramètres du compte](/fr/reference/account-settings-keys/)
