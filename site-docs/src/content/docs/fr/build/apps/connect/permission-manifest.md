---
type: how-to
title: Adapter l’interface au manifeste
description: Lisez le manifeste de permissions de l’appelant et adaptez votre interface en conséquence.
audience: [developer]
features: [RBC-11, IAM-14]
sidebar:
  order: 5
verified_at: c5e1886
---

Chaque identifiant d’authentification capable d’appeler l’API peut aussi lire ce qu’il a le droit de tenter. Le manifeste de permissions de `GET /Api/iam/me` liste les chemins de doctypes, les actions et les périmètres de lignes que cet identifiant atteint. Utilisez-le pour masquer des boutons et adapter les commandes de l’interface. Le manifeste n’a qu’une valeur indicative : le serveur revérifie chaque requête et ne tient jamais compte du manifeste.

> **Pour les agents :** Endpoint : `GET /Api/iam/me` — renvoie `permissions` (une table qui associe des clés `"domain.Doctype"` à des listes d’actions), `scopes` (doctype → action → alias de périmètre), `connectivity` et `assistant` (`{access, token_budget, name}`). SDK : `await facet.whoami()` (en cache) → `await facet.can('delete', 'rentals.Booking')` répond `'all' | 'scoped' | 'denied'` ; `await facet.scopes('update', 'rentals.Booking')` lit les alias ; `await facet.refreshRights()` après un changement de rôle ou de grant. Les clés réservées `"*.*"`, `"{domain}.*"` et `"*.*.except.<action>"` sont des entrées du moteur de correspondance, pas des doctypes.

## Quand l’utiliser

Utilisez le manifeste quand :

- vous masquez des boutons ou des entrées de menu que l’appelant ne peut pas utiliser ;
- vous affichez un indicateur de limite quand des périmètres de lignes restreignent une action ;
- vous adaptez votre app aux canaux et à l’assistant que le rôle autorise.

## Avant de commencer

- Un identifiant d’authentification qui appelle l’API : un token de session, un token d’app OAuth ou une clé statique `fct_`. Les trois lisent le manifeste.
- Le modèle d’accès que le manifeste décrit : [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/).
- Comment les apps reçoivent cet accès : [Comment fonctionnent les apps sur Facet](/fr/build/apps/how-apps-work/).

## Étapes

### 1. Lisez le manifeste

Appelez l’endpoint avec votre identifiant d’authentification. Une clé statique utilise le schéma bearer :

```sh
curl -sk $(facet-cli host)/Api/iam/me \
  -H "Authorization: Bearer $(facet-cli apikey)"
```

Un token d’app utilise le schéma DPoP avec une preuve à chaque appel — voir [Liaison DPoP des tokens](/fr/build/apps/connect/dpop/). Au-delà du profil du compte, la réponse porte quatre champs :

| Champ | Contenu |
| --- | --- |
| `permissions` | Une table qui associe des clés `"domain.Doctype"` à des listes d’actions. |
| `scopes` | Une table imbriquée : doctype → action → alias de périmètre. `[]` signifie sans restriction. |
| `connectivity` | Les canaux du rôle actif : `mcp`, `webhook`, `api`, `assistant`. |
| `assistant` | `{access, token_budget, name}` — le contrôle d’accès au chat, le budget (`null` = illimité), et le nom affiché. |

### 2. Reconnaissez les formes de clé

La table `permissions` condense les lignes de permission du rôle. Ces règles produisent chaque clé :

- Une ligne concrète sur `rentals.Booking` arrive sous la clé littérale `"rentals.Booking"`.
- Une ligne couvrant tout le domaine `equipment` arrive sous la clé générique de domaine `"equipment.*"`.
- Une ligne générique garde sa liste d’actions sur le littéral `"*.*"`.
- Une ligne générique avec exceptions les condense action par action sous `"*.*.except.<action>"`, par exemple `"*.*.except.create"`. La valeur liste les chemins retranchés.
- Une clé n’apparaît que si son condensé n’est pas vide. Une clé de doctype ne contient jamais `*`.

La table `scopes` reflète les règles de lignes. `scopes["rentals.Booking"]["update"]` vaut `[]` quand le droit de mise à jour est sans restriction, ou une liste d’alias comme `["mine"]` quand des périmètres de lignes s’appliquent. Les lignes génériques se condensent sous la clé `scopes` `"*.*"` ; les lignes couvrant tout un domaine se condensent sous la clé `"{domain}.*"`.

Voici un manifeste réel. Lucía Ferrer détient le rôle `warehouse` de Brightwater — des lignes couvrant tout `equipment` et `core`, des lignes de lecture concrètes ailleurs :

```json
{
  "active_role": "iam.Roles.warehouse",
  "channel": "session",
  "connectivity": ["api", "mcp", "assistant"],
  "permissions": {
    "equipment.*": ["*"],
    "rentals.Booking": ["read"],
    "rentals.BookingLine": ["read"],
    "clients.Company": ["read"],
    "clients.Contact": ["read"],
    "core.Comment": ["*"],
    "core.Attachment": ["*"]
  }
}
```

La ligne couvrant tout le domaine `{"on": "equipment", "action": "*"}` s’est condensée sous la clé `"equipment.*"`. Ravi détient le rôle `admin` créé par l’initialisation ; son manifeste couvre tout : `"*.*": ["*"]`.

### 3. Associez une clé dans le bon ordre

Le moteur du SDK vérifie chaque clé concrète, du doctype de premier niveau
jusqu’au chemin complet, puis la clé générique de domaine et la clé générique
globale. Il rassemble toutes les clés qui accordent le droit. Une correspondance sans restriction répond
`'all'` ; sinon, les correspondances avec périmètre répondent `'scoped'`.

1. Clés concrètes : `"rentals.Booking"` accorde ce chemin et les chemins
   descendants, comme `rentals.Booking.Line`, sous réserve des exceptions
   portées par la même clé.
2. Clé générique de domaine : `"equipment.*"` accorde chaque chemin du domaine,
   y compris les descendants.
3. Clé générique globale : `"*.*"` accorde chaque chemin. Une entrée
   `"*.*.except.<action>"` ou `"*.*.except.*"` retire l’action vérifiée quand
   son chemin est égal à la cible ou en est un préfixe. Une entrée sur
   `core.DocType` exclut aussi `core.DocType.Comment`. Une exception portée par
   `"*.*"` ne supprime pas un droit accordé par une autre clé concrète.

Lisez les alias de périmètre de chaque clé qui accorde le droit : la clé
concrète, la clé `scopes["{domain}.*"]` pour un grant de domaine, ou
`scopes["*.*"]` pour le grant global.

:::caution
Le moteur du SDK ne remplace pas les contrôles backend sur les enfants. Pour
un chemin sidecar, le backend laisse une ligne de l’hôte couvrir le chemin
imbriqué par préfixe. Pour un chemin de composition parent-enfant, il contrôle
chaque niveau. Chaque niveau exige une ligne exacte sur le doctype nu de ce
niveau, ou une clé générique de domaine ou globale applicable. Une ligne
concrète ancêtre ne suffit pas à prouver que le serveur servira l’enfant. Les
métadonnées et les enfants de définition de `core.DocType` ont leurs propres
contrôles.
:::

Un rôle semblable à celui d’un éditeur illustre les exceptions avec un seul exemple. Il lit et crée partout. Il ne peut pas créer les paramètres système. Il met à jour et supprime les sociétés :

```json
{
  "permissions": {
    "*.*": ["create", "read"],
    "*.*.except.create": ["core.SystemSettings"],
    "crm.Company": ["update", "delete"],
    "hr.*": ["read"]
  },
  "scopes": {
    "*.*": { "create": [], "read": [] },
    "crm.Company": { "update": ["mine"], "delete": [] },
    "hr.*": { "read": ["team"] }
  }
}
```

### 4. Utilisez les aides du SDK

Le SDK fait correspondre les deux formes de manifeste pour vous :

```ts
import { createFacetClient, oauthBrowser } from '@facetapp/sdk';

const auth = oauthBrowser({ slug: 'brw-checkout', redirectUri: `${location.origin}/auth/callback` });
const facet = createFacetClient({ baseUrl: 'https://facet.localhost:3443', auth });

await facet.whoami(); // GET /Api/iam/me — en cache après le premier appel

facet.can('read', 'rentals.Booking'); // Promise<'all' | 'scoped' | 'denied'>
facet.scopes('update', 'rentals.Booking'); // Promise<string[]> — [] signifie sans restriction
await facet.refreshRights(); // re-télécharge après un changement de rôle ou de grant
```

`'all'` signifie sans restriction. `'scoped'` signifie que l’action existe mais que des périmètres de lignes s’appliquent côté serveur — lisez les alias avec `scopes`. `'denied'` signifie qu’aucune clé du manifeste n’atteint le chemin.

:::caution[Adaptez l’interface ; ne contrôlez jamais la sécurité]
Le serveur revérifie chaque requête et ne tient jamais compte du manifeste. Considérez le `404` ou le `403` d’un appel refusé comme la référence. Une réponse `'scoped'` signifie que le serveur restreint les lignes ; lisez les alias avec `scopes` et nommez la limite dans l’interface.
:::

### 5. Lisez le manifeste effectif des appelants limités par l’app

Un token d’app ou une clé propre à l’app lit l’intersection résolue des grants et du rôle, pas le manifeste du rôle lui-même :

- Dans le cas courant, les clés sont des chemins de doctypes concrets issus de l’intersection résolue.
- La création et la mise à jour refusent une cible `domain.*` avec
  `422 wildcard_target`. Si un enregistrement existant contient une forme qui
  n’a pas passé cette validation, le résolveur la tolère encore à l’exécution.
  Une permission de rôle générique peut alors produire la forme générique de
  domaine.
- Il n’y a pas de repli `"*.*"`.
- Un doctype retranché n’apparaît pas du tout. Le condensé qui couvre son propre chemin retire l’action.
- Une exception résiduelle sur des descendants apparaît sous la forme de clé réservée `"crm.Company.except.update"`, pour que le moteur de correspondance la retranche.

Le token de l’app de check-out renvoie exactement les trois doctypes accordés — alors que Ravi, qui s’est connecté, détient le rôle `admin` :

```json
{
  "active_role": "iam.Roles.admin",
  "channel": "api",
  "permissions": {
    "rentals.Booking": ["read"],
    "rentals.BookingLine": ["read"],
    "equipment.Item": ["read", "create", "update"]
  }
}
```

La clé stock-sync présente la même forme pour son rôle épinglé :

```json
{
  "active_role": "iam.Roles.stock_sync",
  "channel": "api",
  "expires_at": null,
  "permissions": {
    "equipment.Item": ["read", "create", "update"]
  }
}
```

Les aides du SDK reconnaissent aussi cette forme. Pour l’app, un document que ses grants ne nomment pas n’existe pas. Voir [Comment fonctionnent les apps sur Facet](/fr/build/apps/how-apps-work/) pour le modèle de grants et de rôle.

## Exemple

Cet exemple adapte une barre d’outils selon le manifeste. Il retire la barre d’outils quand le droit de lecture est refusé, masque le bouton de suppression quand le droit de suppression est refusé, et affiche un indicateur quand le droit de mise à jour est soumis à un périmètre :

```ts
import { createFacetClient, oauthBrowser } from '@facetapp/sdk';

const auth = oauthBrowser({ slug: 'brw-checkout', redirectUri: `${location.origin}/auth/callback` });
const facet = createFacetClient({ baseUrl: 'https://facet.localhost:3443', auth });

// Sur la route de redirection, après la connexion :
await auth.handleCallback(location.href);

await facet.whoami(); // charge et met en cache le manifeste

const toolbar = document.querySelector('#booking-toolbar') as HTMLElement;
const deleteButton = toolbar.querySelector('#delete-booking') as HTMLButtonElement;
const hint = toolbar.querySelector('#scope-hint') as HTMLElement;

if ((await facet.can('read', 'rentals.Booking')) === 'denied') {
	toolbar.remove();
} else {
	deleteButton.hidden = (await facet.can('delete', 'rentals.Booking')) === 'denied';

	const updateScopes = await facet.scopes('update', 'rentals.Booking');
	hint.hidden = updateScopes.length === 0;
	if (updateScopes.length > 0) hint.textContent = 'You can change bookings you own.';
}
```

Avec le token d’app de Ravi de l’étape 5, ce code garde la barre d’outils visible (`read` se trouve sur la clé exacte), masque le bouton de suppression (aucune clé du manifeste n’accorde `delete` — le grant ne le nomme pas), et laisse l’indicateur masqué (les périmètres sont vides).

## Dépannage

**La commande s’affiche, mais l’appel répond `403`.**

Le manifeste est indicatif ; le serveur refuse. Les droits ont changé — appelez `await facet.refreshRights()` et réaffichez l’interface.

**Un bouton manque alors que le rôle accorde l’action.**

Une exception générique couvre le chemin, ou le manifeste est périmé. Vérifiez les clés `"*.*.except.<action>"` et appelez `refreshRights`.

**`*.*` manque pour un token d’app.**

Le manifeste effectif ne porte jamais le repli générique. C’est correct — le grant est le plafond.

**Une itération sur les clés du manifeste affiche les clés réservées.**

Ne parcourez jamais l’une de ces tables pour afficher un doctype. Les clés réservées `"*.*"`, `"{domain}.*"` et `"*.*.except.create"` ne sont pas des doctypes. Appuyez-vous plutôt sur les définitions de doctypes.

## Voir aussi

- [Comment fonctionnent les apps sur Facet](/fr/build/apps/how-apps-work/) — le modèle de grants et de rôle derrière le manifeste effectif.
- [Le SDK TypeScript](/fr/build/apps/data/sdk/) — le client qui fournit `whoami`, `can` et `scopes`.
- [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/) — la grammaire de lignes que le manifeste condense.
- [Les périmètres de lignes](/fr/admin/people/row-scopes/) — ce que signifient les alias de périmètre.
- [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/) — le concept.
- Sources internes sur GitHub : [doc/backend/iam.md](https://github.com/wearefacet/facet/blob/master/doc/backend/iam.md).
- [Sécurité et gouvernance](/fr/discover/security/)
- [Pourquoi un seul rôle à la fois](/fr/admin/under-the-hood/one-role-at-a-time/)
