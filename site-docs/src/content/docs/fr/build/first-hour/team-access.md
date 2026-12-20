---
type: tutorial
title: Donner accès à votre équipe
description: Inviter un collègue, lui attribuer le rôle warehouse, et voir ce que masquent l’étiquette finance et un périmètre de lignes.
audience: [admin]
features: [IAM-06, RBC-01, RBC-02, RBC-04, RBC-05, FE-11]
sidebar:
  order: 5
verified_at: 35d690ca
---

Un nouvel employé rejoint l’entrepôt de Brightwater : Pat Mardell. Il a
besoin du domaine `equipment` — articles, catégories, tickets de maintenance —
et il ne doit jamais voir ce que le matériel a coûté. Tom, le commercial,
travaille déjà dans Facet : il ne voit que les clients qu’il gère, jamais les
autres. Ce tutoriel invite Pat, lui confie le rôle `warehouse`, et se termine
par un regard sur les données avec les yeux de l’équipe.

Trois règles font le travail, chacune réglée une fois et appliquée
partout — listes, espace de travail, API, assistant :

- Un **rôle** rassemble des permissions : les doctypes qu’une personne peut
  lire et modifier. Pat reçoit le rôle `warehouse`.
- Une **étiquette de champ** marque un champ sensible. Un rôle qui ne porte
  pas l’étiquette ne peut pas voir le champ. `purchase_price` porte
  l’étiquette `finance` ; seul `manager` la porte.
- Un **périmètre de lignes** filtre les lignes qu’un rôle atteint. Le rôle
  `sales` de Tom ne lit les entreprises qu’à travers le périmètre
  `my_clients` — les entreprises où il est responsable de compte.

**Vous mettez en place :** un compte avec le rôle `warehouse`, vérifié contre
l’étiquette de champ ; la liste à périmètre de Tom, vérifiée contre le
périmètre de lignes.
**Durée :** environ 15 minutes.
**Prérequis :**

- [Le tutoriel 1](/fr/build/first-hour/run-facet/) — une instance en marche
  avec un compte administrateur (`admin@example.tld` / `admin` sur une
  instance `dev:install`). Chargez l’exemple Brightwater complet avant de
  commencer, avec les étapes de `site-docs/examples/brightwater/README.md`.
  [Le tutoriel 2](/fr/build/first-hour/first-domain/) construit seulement le
  domaine `equipment`. Sur une instance neuve, le README importe trois bundles
  de domaines avant `load.sh`. Ce script crée ensuite trois rôles, quatre
  personnes, deux grants de domaine et les données de démonstration.
- `curl` et `pnpx @facetapp/cli` pour l’étape API, qui utilise deux clés
  personnelles épinglées à deux rôles.

## 1. Créez le compte de Pat

Connectez-vous comme administrateur et ouvrez « Configurer → Accès →
Comptes ». Cliquez sur « Nouveau compte » et remplissez le formulaire —
« E-mail » et « Nom d’affichage » sont les seuls champs requis :

- **E-mail** : `pat@brightwater.example`
- **Nom d’affichage** : `Pat Mardell`

![Le formulaire « Nouveau compte » avec l’e-mail et le nom d’affichage remplis. Le statut initial est actif et l’unité organisationnelle est /.](/screens/build/team-access-3.png)

Cliquez sur « Créer ». La page du compte s’ouvre avec le statut *En attente* —
le compte existe, mais ne porte pas encore d’identifiant.

Trouvez le panneau « Identifiants » et cliquez sur « Générer un mot de
passe ». Facet montre le mot de passe temporaire une seule fois :

![La boîte de dialogue « Mot de passe temporaire généré » : un mot de passe à usage unique avec un bouton « Copier », et une note indiquant qu’il ne s’affiche qu’à cet instant.](/screens/build/team-access-4.png)

:::caution
Transmettez le mot de passe à Pat par un canal sûr — un gestionnaire de mots
de passe, pas un e-mail. Il ne s’affiche qu’une fois. S’il est perdu, cliquez
sur « Régénérer le mot de passe » et remettez le nouveau. Si votre instance a
un SMTP fonctionnel, « Envoyer l’invitation » est l’alternative : Pat reçoit
alors un lien à usage unique.
:::

Pat change le mot de passe à sa première connexion sur l’écran « Définir un
nouveau mot de passe ». Le tutoriel 1 ne montre pas cet écran : l’identifiant
admin de dev saute le changement de mot de passe.

## 2. Attribuez le rôle warehouse

Ouvrez « Configurer → Accès → Affectations » et passez en « Par compte ».
Choisissez Pat dans « Sélectionnez un compte… » — le panneau *Rôles assignés
au compte* démarre vide. Ouvrez le sélecteur « Ajouter un rôle à ce
compte… », choisissez « Warehouse », puis cliquez sur « Affecter un rôle » :

![La page « Affectations » en mode « Par compte » : le rôle Warehouse est assigné à Pat Mardell, avec le badge « par défaut ».](/screens/build/team-access-5.png)

La ligne porte un badge *par défaut* — le premier rôle d’un compte devient son
rôle par défaut. Pat se connecte comme `warehouse` sans rien choisir.

L’exemple Brightwater complet contient déjà le rôle. Ses permissions :

| Sur | Actions |
|---|---|
| `equipment` (tous les doctypes) | read, create, update, delete |
| `rentals.Booking`, `rentals.BookingLine` | read |
| `clients.Company`, `clients.Contact` | read |
| `core.Comment`, `core.Attachment` | read, create, update, delete |

Et une absence qui porte le tutoriel : la carte `visible_tags` du rôle accorde
`default` mais pas `finance`.

## 3. Voyez l’étiquette de champ agir

Pat ouvre un article — par exemple « Main tent 10x15 » — et la page montre
Name, Status, Category, Serial number :

![Une page d’article pour le rôle warehouse : name, status, category et serial number, sans purchase price.](/screens/build/team-access-2.png)

Aucun prix d’achat sur la page. Le champ n’existe pas pour ce rôle — il n’est
pas masqué par un vide, il est absent.

La même requête depuis l’API montre le même filtre. Chaque appel API présente
son propre identifiant. Connectez-vous comme Pat et élisez `warehouse` sur
l’écran de consentement. La session `connect`, limitée à l’app, ne peut pas
émettre de clé. Dans **Mes paramètres → Clés API**, créez une clé personnelle
épinglée à `iam.Roles.warehouse`, puis stockez-la et lisez-la. Une requête par
bearer ne porte pas de cookie, donc elle n’a pas besoin d’en-tête
`X-Requested-With` :

```sh
cd /path/to/your/dev-stack/folder
pnpx @facetapp/cli connect
pnpx @facetapp/cli apikey --set -
PAT_KEY=$(pnpx @facetapp/cli apikey)
HOST=$(pnpx @facetapp/cli host)
```

Comme Pat :

```sh
curl -skg -H "Authorization: Bearer $PAT_KEY" \
  "$HOST/Api/equipment/Item/EQ-2026-0001"
```

```json
{"data":{"name":"Main tent 10x15","status":"out","category":"equipment.Category.…","serial_number":"TN-10015-A"}}
```

Comme Nadia (le rôle `manager`, qui porte l’étiquette `finance`), élisez
`manager` et créez une clé `manager` de la même façon :

```sh
pnpx @facetapp/cli connect
pnpx @facetapp/cli apikey --set -
NADIA_KEY=$(pnpx @facetapp/cli apikey)

curl -skg -H "Authorization: Bearer $NADIA_KEY" \
  "$HOST/Api/equipment/Item/EQ-2026-0001"
```

```json
{"data":{"name":"Main tent 10x15","status":"out","category":"equipment.Category.…","serial_number":"TN-10015-A","purchase_price":{"value":"4800.00","currency":"EUR"}}}
```

Un champ, deux réponses. La vérification s’exécute sur chaque chemin de
lecture — liste, lecture unitaire, recherche, export — si bien qu’un rôle qui
n’a pas l’étiquette ne peut atteindre la valeur nulle part.

## 4. Voyez le périmètre de lignes agir

Tom se connecte et ouvre « Clients → Company ». La liste montre cinq lignes :

![La liste des clients de Tom montre exactement cinq entreprises, celles qu’il gère.](/screens/build/team-access-1.png)

Les dix entreprises de Brightwater sont dans la base ; Tom n’atteint que les
cinq où il est responsable de compte. La règle est portée par son rôle
`sales` : la permission de lecture sur `clients.Company` porte le périmètre
`my_clients`,
que l’exemple définit sur le doctype Company comme « les entreprises dont le
responsable de compte est moi » (`account_manager = $self`).

Une ouverture directe de l’URL d’une autre entreprise répond *not found* —
Facet ne confirme pas que la ligne existe.

## 5. Vérifiez la trace

Ouvrez « Configurer → Journal d’audit » et cherchez les changements du jour :
le compte de Pat créé et le rôle Warehouse attribué. Sa première connexion et
son changement de mot de passe figurent dans le journal des connexions. Ces
journaux enregistrent les écritures et les changements de compte, pas chaque
lecture ou décision d’accès.

## Ce que vous avez appris

- Un rôle est un ensemble de permissions. Un compte peut commencer sans rôle ;
  le premier rôle attribué devient le rôle par défaut.
- Une étiquette de champ cache un champ à tout rôle qui ne la porte pas —
  dans l’interface comme dans l’API.
- Un périmètre de lignes limite les lignes qu’une permission atteint ; une
  ouverture directe d’une ligne hors du périmètre répond not found.
- Le journal d’audit enregistre les changements de comptes et de rôles que
  vous avez faits.

## Voir aussi

- [Rôles et permissions](/fr/admin/people/roles-and-permissions/) —
  le modèle de permissions complet.
- [Masquer un champ à certains rôles](/fr/admin/people/hidden-fields/) — les
  étiquettes de champ en profondeur, y compris la règle du refus par défaut.
- [Montrer à chaque rôle seulement ses propres lignes](/fr/admin/people/row-scopes/) —
  la grammaire des périmètres : `$self`, ensembles de contexte, opérateurs.
- [Attribuer des rôles](/fr/admin/people/assign-roles/) — les comptes
  multi-rôles et le choix du rôle actif.
- [Personnes et accès](/fr/admin/people/)
- [Syntaxe des lignes de permission](/fr/reference/permission-syntax/)

## Pour aller plus loin

Votre équipe travaille dans Facet et vos données sont gouvernées. Dans
[Connecter un agent IA](/fr/build/first-hour/connect-an-agent/), vous attachez
un client MCP aux mêmes rôles, si bien qu’un assistant répond aux questions
sous les mêmes règles — et laisse la même trace d’audit.
