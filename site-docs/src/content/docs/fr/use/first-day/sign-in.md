---
type: how-to
title: Connexion, MFA et mot de passe
description: Connectez-vous à Facet, configurez l’authentification multifacteur (MFA) et réinitialisez votre mot de passe.
audience: [user]
features: [FE-01, IAM-01, IAM-03, IAM-04, IAM-05, IAM-10]
sidebar:
  order: 2
verified_at: eee55a2
---

Vous vous connectez à Facet avec votre adresse e-mail et votre mot de passe.
Votre organisation peut exiger une seconde vérification à la connexion :
l’authentification multifacteur (MFA). Les écrans de connexion utilisent le
terme authentification à deux facteurs. Suivez les étapes pour votre première
connexion, la MFA ou la réinitialisation du mot de passe.

![Écran de connexion Facet avec les champs e-mail et mot de passe et le bouton Se connecter.](/screens/use/first-day-sign-in-1.png)

## Avant de commencer

- **Le premier mot de passe.** Votre administrateur vous le communique : un mot
  de passe temporaire ou un lien d’invitation dans un e-mail.
- **Une application d’authentification.** Pour la MFA, vous avez besoin d’une
  application. Facet fonctionne avec des applications comme 1Password, Authy et
  Aegis.

## Étapes

### 1. Ouvrez la page de connexion

Ouvrez l’adresse fournie par votre organisation. La page montre **E-mail**,
**Mot de passe** et un bouton **Se connecter**.

### 2. Saisissez votre e-mail et votre mot de passe

1. Saisissez votre adresse e-mail dans **E-mail**.
2. Saisissez votre mot de passe dans **Mot de passe**.
3. Sélectionnez **Se connecter**.

Quand le mot de passe est faux, Facet affiche les tentatives restantes :
« Identifiants invalides. 3 tentatives restantes. » Après trop d’échecs, la
connexion est bloquée pendant environ 5 minutes.

### 3. Définissez votre premier mot de passe

Votre première connexion dépend des informations envoyées par votre
administrateur.

- **Un mot de passe temporaire.** Connectez-vous avec ce mot de passe. Facet
  affiche *« Définir un nouveau mot de passe »*. Saisissez le mot de passe
  actuel, un nouveau mot de passe d’au moins 8 caractères, puis répétez le
  nouveau mot de passe. Sélectionnez **Enregistrer le mot de passe et
  continuer**. Facet vous connecte avec le nouveau mot de passe.
- **Un lien d’invitation.** Ouvrez le lien de l’e-mail. La page affiche
  *« Choisir un nouveau mot de passe »*. Saisissez un nouveau mot de passe
  d’au moins 8 caractères et sélectionnez **Définir le mot de passe**. Facet
  vous connecte.

![Écran Définir un nouveau mot de passe pour un compte avec un mot de passe temporaire.](/screens/build/run-facet-3.png)

### 4. Saisissez le code de votre application d’authentification

Si la MFA est activée pour votre compte, l’écran *« Authentification à deux
facteurs »* s’affiche pendant la connexion.

1. Ouvrez votre application d’authentification.
2. Saisissez le code à 6 chiffres pour Facet.
3. Sélectionnez **Vérifier**.

Le code change toutes les 30 secondes. Si vous ne pouvez pas accéder à
l’application, sélectionnez **Utiliser un code de secours** et saisissez l’un de
vos codes enregistrés.

### 5. Configurez la MFA lorsque Facet la demande

Facet peut vous demander de configurer la MFA pendant la connexion :

- **Votre organisation exige la MFA.** L’écran *« Configurer l’authentification
  à deux facteurs »* reste affiché tant que la configuration n’est pas terminée.
  Vous ne pouvez pas revenir en arrière.
- **Votre organisation recommande la MFA.** Après la connexion, Facet affiche la
  même configuration. Vous pouvez sélectionner **Passer pour l’instant**. Facet
  vous la demande à nouveau lors de la prochaine connexion.

Pour configurer la MFA :

1. Scannez le code QR avec votre application d’authentification. Si le scan est
   impossible, sélectionnez **Copier le secret dans le presse-papiers** et
   collez la valeur de **Clé de saisie manuelle** dans votre application.
2. Saisissez le code à 6 chiffres de l’application et sélectionnez **Vérifier et
   activer**.
3. Facet affiche 10 codes de secours sous la forme `xxxx-xxxx`.
4. Conservez les codes dans un endroit sûr. Chaque code fonctionne une seule
   fois, lorsque votre application d’authentification n’est pas disponible.
5. Sélectionnez **J’ai enregistré mes codes de secours**.

:::caution
Facet affiche les codes de secours une seule fois. Si vous perdez ces codes et
votre application d’authentification, un administrateur doit réinitialiser la
MFA de votre compte.
:::

:::note
Vous configurez la MFA à la connexion. Les pages de paramètres n’ont pas de
section MFA.
:::

### 6. Connectez-vous avec l’authentification unique

Si votre organisation a configuré l’authentification unique (SSO), la page de
connexion montre un bouton **Continuer avec** par fournisseur. Sélectionnez
votre fournisseur et suivez ses étapes. Lorsque le serveur impose le SSO, les
champs de mot de passe et le lien **Mot de passe oublié ?** sont masqués.

Si la connexion avec le fournisseur n’aboutit pas, Facet revient à la page de
connexion. Réessayez. Si l’échec se répète, contactez votre administrateur.

### 7. Réinitialisez votre mot de passe par e-mail

Vous pouvez réinitialiser votre mot de passe sans vous connecter.

1. Ouvrez la page de connexion et sélectionnez **Mot de passe oublié ?**.
2. Saisissez votre adresse e-mail dans **Identifiant**.
3. Sélectionnez **Envoyer le lien de réinitialisation**.
4. Facet affiche *« Vérifiez votre boîte de réception »* et la durée de validité
   du lien.
5. Ouvrez l’e-mail et sélectionnez le lien. Si l’e-mail n’arrive pas, vérifiez
   le dossier des courriers indésirables.
6. La page affiche *« Choisir un nouveau mot de passe »*. Saisissez un nouveau
   mot de passe d’au moins 8 caractères et sélectionnez **Définir le mot de
   passe**.
7. Facet revient à la page de connexion et affiche *« Mot de passe mis à jour.
   Connectez-vous avec votre nouveau mot de passe. »*

### 8. Déconnectez-vous

1. Sélectionnez votre nom en bas de la barre latérale.
2. Sélectionnez **Déconnexion**.

Votre session se termine aussi à son expiration (14 jours par défaut), lorsque
vous la révoquez dans vos paramètres ou lorsque Facet détecte un token de
session réutilisé. Voir [Vos paramètres et clés API](/fr/use/account/) pour
consulter vos sessions.

## Dépannage

### Le mot de passe ne fonctionne pas

1. Vérifiez les fautes de frappe dans l’adresse e-mail et le mot de passe.
2. Vérifiez que Caps Lock est désactivé. Le message d’erreur affiche les
   tentatives restantes.
3. Attendez et réessayez. Après trop d’échecs, la connexion est bloquée pendant
   environ 5 minutes.

### Le code ne fonctionne pas

Attendez un nouveau code et saisissez-le immédiatement. Un code déjà utilisé ne
fonctionne plus. Après 5 codes incorrects, la connexion est bloquée pendant
environ 5 minutes.

### Vous avez perdu votre application d’authentification

1. Sélectionnez **Utiliser un code de secours** sur l’écran *« Authentification
   à deux facteurs »*.
2. Saisissez l’un des codes enregistrés. Chaque code fonctionne une seule fois.
3. Demandez à un administrateur de réinitialiser la MFA. Ensuite, connectez-vous
   et configurez à nouveau la MFA.

### L’étape du code a expiré

L’étape du code reste ouverte pendant 5 minutes. Quand elle se ferme, Facet
affiche *« La session de vérification a expiré. Veuillez vous reconnecter. »*
Recommencez la connexion et saisissez un nouveau code.

### Le lien de réinitialisation ne fonctionne pas

Chaque lien ne fonctionne qu’une fois et expire par défaut après 24 heures.
Quand Facet affiche *« Ce lien de réinitialisation est invalide ou a expiré. »*,
demandez un nouveau lien. Sélectionnez **Mot de passe oublié ?** sur la page de
connexion. Un nouveau lien remplace l’ancien.

### L’e-mail de réinitialisation n’arrive pas

Vérifiez le dossier des courriers indésirables. Facet affiche la même
confirmation pour chaque adresse. Cette confirmation ne révèle pas si le compte
existe. Si vous ne recevez rien, demandez à votre administrateur.

## Voir aussi

- [Le tableau de bord](/fr/use/first-day/dashboard/) — première page après la
  connexion.
- [Vos paramètres et clés API](/fr/use/account/) — consultez vos sessions actives
  et créez des clés API.
- [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/) — influence
  du rôle de connexion sur le contenu visible.
- [Sécurité et gouvernance](/fr/discover/security/) — protection des comptes,
  des sessions et des secrets par Facet.
