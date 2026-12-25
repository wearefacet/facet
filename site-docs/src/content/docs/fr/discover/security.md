---
title: Sécurité et gouvernance
description: Découvrez comment Facet protège l’identité, les accès, l’historique et les secrets, et où vos données sont stockées.
type: explanation
audience: [evaluator, admin]
features: [IAM-*, RBC-*, AUD-*, DOC-09]
verified_at: eee55a2
sidebar:
  order: 5
---

Vous devez répondre au questionnaire de sécurité. Cette page présente les réponses de Facet sous forme d’affirmations courtes : identité, accès, historique, secrets et localisation des données. Chaque affirmation renvoie à la page qui l’illustre en pratique. Facet ne détient aucune certification de sécurité et cette page ne fait aucune promesse de conformité. Vous pouvez vérifier ce que le produit fait.

## Identité

- **Un compte par personne.** Les administrateurs créent des comptes ou invitent des personnes par courriel. Il n’y a pas d’inscription publique. Voir [Gérer les comptes](/fr/admin/people/accounts/).
- **Options de connexion :** mot de passe, MFA avec une app d’authentification et des codes de secours à usage unique, SSO via OIDC et clés API pour les programmes. Voir [Exiger la MFA](/fr/admin/people/mfa/) et [Authentification unique (OIDC)](/fr/admin/people/sso/).
- **Vous pouvez exiger la MFA** pour les comptes que vous choisissez.
- **Le verrouillage est automatique.** Dix tentatives de mot de passe infructueuses sur un compte le verrouillent. Vingt tentatives de mot de passe infructueuses depuis une même adresse provoquent le même verrouillage. Les tentatives MFA sont comptées séparément. Voir [Sessions et verrouillages](/fr/admin/people/sessions-lockouts/).
- **Les sessions sont conservées côté serveur, dans Redis.** Un refresh token ne fonctionne qu’une fois. Réutiliser un ancien refresh token invalide la session et cet événement est enregistré.
- **Les tokens d’accès sont des JWT signés** avec un algorithme de signature unique et fixe : ES256.
- **Un journal des connexions** enregistre les connexions, les déconnexions, les verrouillages et les changements de sécurité, tels que les changements de mot de passe ou de clé. Les refus par les apps et par le SSO sont également enregistrés.

## Accès

- **Les règles sont attachées aux rôles.** Chaque rôle porte des lignes de permission. Une ligne précise une action, un type d’enregistrement et les lignes concernées :

  ```json
  {
    "action": "read",
    "on": "clients.Company",
    "scope": ["$my_clients"]
  }
  ```

  Voir [Rôles et permissions](/fr/admin/people/roles-and-permissions/).
- **Les lignes :** un périmètre filtre les enregistrements auxquels un rôle peut accéder — dans les listes, la recherche, l’API, les apps et les données auxquelles l’assistant peut accéder. Voir [Ne montrer à chaque rôle que ses propres lignes](/fr/admin/people/row-scopes/).
- **Les champs :** une étiquette masque un champ à la lecture et interdit toute écriture dans ce champ. Voir [Cacher un champ à certains rôles](/fr/admin/people/hidden-fields/).
- **Un rôle à la fois.** Chaque requête s’exécute avec exactement un rôle ; les rôles ne fusionnent jamais. L’historique reste ainsi exact : il indique qui a effectué l’action et avec quel rôle. Voir [Attribuer les rôles](/fr/admin/people/assign-roles/).
- **Personne ne peut dépasser ses propres droits.** Personne ne peut attribuer un rôle de niveau supérieur au sien, modifier un compte de niveau supérieur ou élargir un rôle au-delà de ses propres droits. Voir [Qui peut changer les rôles](/fr/admin/people/who-can-change-roles/).
- **Les apps appliquent le refus par défaut.** Les accès d’une app correspondent à l’intersection entre les droits de l’utilisateur connecté et ceux de l’app. L’accès est refusé dès que l’un des deux l’interdit. Voir [Contrôler les accès des apps](/fr/admin/apps-access/app-grants/).
- **Les appels non authentifiés ont très peu de droits.** Ils s’exécutent avec un seul rôle `anonymous` modifiable, qui n’accorde presque aucun droit par défaut ; seul un rôle de niveau 100 peut le modifier ou le supprimer. Supprimez ce rôle et les appels non authentifiés répondent `401`.

## Historique

- **Chaque modification est enregistrée** : qui l’a faite, quand et via quelle app. Cela concerne les modifications normales, l’automatisation et les changements de l’assistant. Voir [Voir qui a fait quoi](/fr/admin/history/audit/).
- **Caviardage.** Les réponses d’audit indiquent ce qui a été masqué à l’appelant. Les valeurs sensibles restent masquées pour toute personne sans les droits nécessaires.
- **Retour arrière.** Vous pouvez ramener un document à un état antérieur. Cette opération peut aussi restaurer un document supprimé. Voir [Effectuer un retour arrière](/fr/admin/history/roll-back/).
- **Le journal a une limite que vous fixez.** Vous définissez la durée de conservation de l’historique complet : 180 jours par défaut. L’historique plus ancien est compacté en instantanés. Le retour arrière couvre toute la fenêtre de rétention. Voir [Rétention : ce qui est conservé](/fr/admin/history/retention/).

## Secrets

- **Un champ marqué comme secret n’apparaît jamais dans le document ni dans l’historique.** Le client fournit la valeur une seule fois. Facet la stocke séparément, hachée (bcrypt pour les mots de passe) ou chiffrée (AES-256-GCM). Voir [Champs secrets et champs en écriture seule](/fr/build/model/data/secret-fields/).
- **Aucune lecture ne renvoie de valeur secrète**, que ce soit par HTTP, par les scripts, par les exports ou par les copies. Les appelants ne peuvent la vérifier ou la révéler que côté serveur.
- **Les champs en écriture seule** reçoivent des valeurs en entrée et ne sont jamais stockés avec le document. Ils n’apparaissent donc jamais dans les lectures ni dans l’historique.

## Où sont stockées vos données

- **Dans votre PostgreSQL et votre stockage de fichiers, sur l’infrastructure où vous exécutez Facet.** Aucune donnée ne sort sauf si vous l’envoyez. Les fichiers sont stockés sur un disque local ou un stockage compatible S3 que vous configurez. Voir [Stockage de fichiers](/fr/admin/configure/file-storage/).
- **Un fichier de configuration par environnement.** Les valeurs secrètes peuvent venir de variables d’environnement plutôt que du fichier. Voir [Fichiers de configuration](/fr/admin/configure/configuration-files/).
- **Les horodatages sont stockés en UTC.**

## Exploitation chez vous

Facet est un logiciel auto-hébergé : vous exploitez les serveurs. La pile de conteneurs fournie compte cinq services — PostgreSQL, Redis, le backend, le frontend et une passerelle TLS. Le déploiement depuis le code source est également possible. Voir [Déployer avec des conteneurs](/fr/admin/install/containers/) et [Déployer en production](/fr/admin/install/production/).

:::tip
Présentez cette page lors de la revue de sécurité. Chaque affirmation renvoie à la page qui illustre sa mise en pratique. Les documents d’ingénierie correspondants se trouvent dans le dépôt, sous `doc/backend/` — votre auditeur peut lire [rbac.md](https://github.com/wearefacet/facet/blob/master/doc/backend/rbac.md), [iam.md](https://github.com/wearefacet/facet/blob/master/doc/backend/iam.md), [audit.md](https://github.com/wearefacet/facet/blob/master/doc/backend/audit.md) et [secrets.md](https://github.com/wearefacet/facet/blob/master/doc/backend/secrets.md).
:::

## Voir aussi

- [Vue d’ensemble](/fr/discover/how-it-works/) — où les contrôles se situent dans le chemin d’une requête.
- [Rôles et permissions](/fr/admin/people/roles-and-permissions/) — le modèle d’accès en pratique.
- [Voir qui a fait quoi](/fr/admin/history/audit/) — la piste d’audit au quotidien.
- [Licence et services](/fr/discover/licensing-and-services/) — la licence applicable aux sources liées ci-dessus.
