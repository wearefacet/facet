---
title: Lire le schéma de l’app
description: Récupérez en un appel les permissions, les grants et les schémas de doctypes que votre app peut atteindre, par l’endpoint de découverte.
type: how-to
audience: [developer]
features: [APP-13]
verified_at: 4e452a2
sidebar:
  order: 6
---

Votre app ou votre agent de code doit savoir ce qu’il a le droit d’appeler :
quels doctypes, quels champs, quelles actions. Demandez-le à l’instance au
lieu de le deviner. Un appel à l’endpoint de découverte renvoie tout ce que
l’app peut atteindre : les permissions que porte l’identifiant, les grants
déclarés par l’app, et le schéma de chaque doctype accessible à
l’identifiant.

> **Pour les agents :** Appelez `GET /Api/iam/apps/<slug>/discovery` avec
> l’identifiant de l’app (un token d’app DPoP ou une clé d’API possédée par
> l’app, `Authorization: Bearer fct_…`). La réponse porte `app`, `role`,
> `permissions`, `scopes`, `grants` et `doctypes` — noms de champs, types et
> actions, restreints à ce que l’identifiant atteint. La réponse porte un
> `ETag` fort ; renvoyez-le en `If-None-Match`, et un `304` signifie que
> rien n’a changé. Un appelant refusé reçoit `404` — le corps ne nomme rien.

## Quand l’utiliser

Appelez l’endpoint de découverte quand :

- Vous construisez une app sur une instance Facet et avez besoin des vrais
  noms de champs, des vrais types et des vraies actions — rien d’inventé.
- Vous écrivez un prompt d’agent de code et voulez le schéma dans le
  contexte de l’agent avant qu’il n’écrive du code.
- Votre app démarre et doit s’adapter à un schéma qui a pu bouger depuis le
  démarrage précédent.

Pour la modélisation des domaines, et non pour le code d’une app, voir
[Bâtir des domaines avec un agent](/fr/build/model/in-files/with-a-coding-agent/).

## Avant de commencer

- Une instance Facet en fonctionnement, et une app enregistrée dessus (le
  slug). L’exemple de cette page utilise le slug `brw-checkout`.
- Un identifiant. Deux sortes fonctionnent, et elles répondent avec la même
  structure :
  - **Identifiant d’app** — un token d’app (`Authorization: DPoP <token>`)
    ou une clé d’API possédée par l’app (`Authorization: Bearer fct_…`).
    L’endpoint sert le rôle épinglé de l’app elle-même. Le slug doit
    désigner l’app à laquelle l’identifiant appartient.
  - **Identifiant de compte** — un cookie de session navigateur ou une clé
    d’API de compte. L’endpoint sert le rôle actif de l’appelant, ou le rôle
    nommé par `?role=<id>` quand le compte le porte. C’est le canal de
    construction : le développeur demande « que verrait ce rôle à travers
    l’app ? ».
- Les deux réponses coïncident : pour un même rôle, la réponse de
  construction et la réponse d’exécution sont identiques à l’octet près.

## Étapes

### 1. Appeler l’endpoint

```sh
curl -sk -H "Authorization: Bearer fct_…" \
  https://facet.localhost:3443/Api/iam/apps/brw-checkout/discovery \
  | jq '{role, permissions, doctypes: (.doctypes | keys)}'
```

La réponse nomme le rôle épinglé, les actions que l’identifiant porte pour
chaque doctype, et les doctypes que l’identifiant atteint :

```json
{
  "role": "iam.Roles.checkout",
  "permissions": {
    "sales.Order": ["read", "create", "update"]
  },
  "doctypes": ["sales.Order"]
}
```

### 2. Lire le payload

| Clé | Contenu |
| --- | --- |
| `app` | `id`, `slug`, `display_name`, `description` — pas de `client_id`, pas d’URI de redirection, pas de secrets |
| `role` | Le rôle qui a servi à résoudre la réponse |
| `permissions` | Les noms d’actions par id de doctype, par exemple `"sales.Order": ["read", "update"]` |
| `scopes` | Les alias de périmètre par doctype et par action, par exemple `{"sales.Order": {"read": ["mine"]}}` |
| `grants` | Les grants déclarés par l’app, chaque action avec son drapeau `required` et son état `active` pour ce rôle |
| `doctypes` | Un schéma par doctype que le périmètre atteint, y compris les enfants de composition d’un doctype atteint : `fields`, `actions`, `children`, `member_of`, `sidecars`, `scopes` |

Les schémas de `doctypes` portent les vrais noms de champs et les vrais
types, sans les champs que le rôle ne peut pas voir, et avec les actions
nommées restreintes à celles qui sont accordées. Un doctype que le
périmètre n’atteint pas n’apparaît pas — la réponse est une tranche, pas
l’installation. Un grant sur un doctype parent amène aussi les schémas de
ses enfants de composition — chacun seulement quand le rôle porte une ligne
pour l’action à chaque niveau du chemin de cet enfant ; c’est la même règle
de chaîne que l’API applique aux lignes.

### 3. Revalider au lieu de retélécharger

La réponse porte un `ETag` fort et répond
`Cache-Control: private, no-cache`. Renvoyez l’`ETag` à chaque appel
suivant :

```sh
curl -sk -H "Authorization: Bearer fct_…" \
  -H "If-None-Match: \"<etag>\"" \
  https://facet.localhost:3443/Api/iam/apps/brw-checkout/discovery
```

`200` renvoie le payload à jour ; `304` signifie que rien n’a changé. Une
app qui appelle la découverte à chaque démarrage n’effectue qu’un seul GET
conditionnel.

### Utiliser le SDK ou la CLI

Le SDK TypeScript enveloppe l’endpoint et tient son propre magasin d’ETags,
si bien qu’un client qui appelle `discovery()` à chaque démarrage revalide
tout seul :

```ts
const discovery = await facet.discovery('brw-checkout');
```

Un appel refusé lève `NotFoundError`.

La CLI développeur écrit le payload dans un fichier et le revalide à chaque
exécution suivante — le fichier reste intact tant que la réponse vaut
`unchanged` :

:::note
Lancez la commande dans le dossier du projet de l’app, après que
`pnpx @facetapp/cli init` a écrit `facet.config.json` — la commande lit
l’adresse de l’instance et le slug de l’app dans ce fichier.
:::

```sh
pnpx @facetapp/cli discover --out facet.schema.json
```

## Codes de statut

| Statut | Quand |
| --- | --- |
| `401` | Identifiant manquant ou invalide |
| `404` | Slug inconnu, l’app n’est pas active, le rôle ne peut pas ouvrir l’app, le périmètre résolu est vide, ou un identifiant d’app a demandé une autre app |
| `422` | `?role=` sur un identifiant d’app ; `?role=` nomme un rôle que le compte ne porte pas ou ne peut pas résoudre |

Chaque refus prend la forme de l’unique `404` sans divulgation — le corps
ne nomme rien — sauf les deux cas `422`, qui nomment le problème du
paramètre de requête.

:::tip
Un grant sur un doctype suffit pour lire sa définition via
`GET /Api/core/DocType` — l’app n’a besoin d’aucun grant
`read core.DocType`. Pour un identifiant d’app, ce registre n’affiche jamais
plus que cet endpoint : la découverte est la source faisant foi pour le
schéma de l’app, et elle porte aussi les enfants de composition d’un
doctype atteint.
:::

## Dépannage

**L’endpoint répond `404` et vous attendiez un payload.**

Parcourez la liste : le slug est mal orthographié, l’app est `draft` ou
`disabled`, le rôle ne porte pas une action exigée par un grant, ou le
périmètre résolu est vide. Avec un identifiant de compte, essayez le rôle
du propriétaire de l’app via `?role=`.

**L’endpoint répond `422` sur un token d’app.**

Les identifiants d’app épinglent leur rôle. Retirez le paramètre `?role=` ;
connectez-vous avec un compte si vous avez besoin de la vue d’un autre
rôle.

**L’objet `doctypes` ne contient pas un doctype dont votre app a besoin.**

Le rôle qui a servi à résoudre la réponse n’atteint pas ce doctype.
Corrigez le rôle, ou ajoutez le grant sur l’app — puis appelez de nouveau.

## Voir aussi

- [Bâtir des apps avec un agent de code](/fr/build/apps/agents/coding-agents/) —
  le flux de travail de l’agent ; l’étape 4 remet le payload de découverte à
  l’agent.
- [Utiliser l’API REST](/fr/build/apps/data/rest-api/) — les routes de
  documents que ces schémas décrivent.
- [Le SDK TypeScript](/fr/build/apps/data/sdk/) — des appels typés, dont
  `facet.discovery()`.
- [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/) — les
  grants et le périmètre effectif derrière la réponse.
