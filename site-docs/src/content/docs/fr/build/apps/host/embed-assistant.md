---
title: "Intégrer l’assistant à votre app"
description: "Montez le chat de l’assistant Facet dans votre app avec le package @facetapp/chat."
type: how-to
audience: [developer]
features: [APP-11, AI-03]
verified_at: eee55a2
sidebar:
  order: 1
---

`@facetapp/chat` monte l’assistant Facet dans votre app, attaché à l’assistant
propre à votre app. Le backend gère le modèle, le prompt et les outils. Le
package prend en charge l’interface : deux custom elements, une façade à un seul
appel, et un driver HTTP. Votre app fournit ses identifiants par une seule
fonction, et le package ne les voit jamais.

> **Pour les agents :** contrôle d’accès : `const gate = await facet.assistant()`
> — `{access, configured, token_budget, name}` ; masquez le lanceur quand
> `gate.access` est faux. Installation : `pnpm add @facetapp/chat`. Auth :
> passez un `fetch` qui ajoute `Authorization: DPoP <token>` (une preuve
> `DPoP` fraîche par requête quand le token est lié) et
> `X-Requested-With: XMLHttpRequest` — POST/PATCH sans lui répond `403`.
> Montage : `FacetAssistant.open({ baseUrl, fetch: hostFetch, appId, locale: 'fr' })` ou
> `FacetAssistant.mount('#chat-root', config)` ; `close()` masque,
> `destroy()` retire. Route : `POST /Api/assistant/app/conversations`, puis
> flux (SSE).

## Quand l’utiliser

Intégrez l’assistant quand :

- Vous donnez un assistant aux comptes de votre app sans construire
  d’interface de chat.
- Vous voulez que le rail des conversations, le streaming et le rendu des
  outils soient gérés pour vous.
- Vous avez besoin d’un mock scripté pour les tests et le travail hors ligne.

## Avant de commencer

Trois conditions doivent être remplies avant l’ouverture d’une
conversation :

- L’appelant est attaché à une app : un token d’app OAuth. Voir
  [Connexion utilisateur : OAuth 2.1 + PKCE](/fr/build/apps/connect/user-login/)
  et [Liaison des tokens par DPoP](/fr/build/apps/connect/dpop/).
- Le drapeau `assistant_enabled` de l’app est actif. L’admin de l’app le règle
  sur l’onglet Paramètres ; l’enregistrement du réglage exige `update` sur
  `app.App`. Le champ facultatif `assistant_prompt` sur le même onglet ajoute
  au prompt des instructions propres à l’app.
- La connectivité du rôle de l’appelant liste le canal `assistant`.

Sur l’instance de dev Brightwater, une session obtient cette réponse du
contrôle (l’app de check-out a son assistant éteint, donc `access` vaut `false`
pour elle) :

```json
{
  "access": true,
  "configured": true,
  "token_budget": null,
  "name": "Assistant"
}
```

Vérifiez ce contrôle depuis votre app avec le SDK :

```ts
import { createFacetClient, oauthBrowser } from '@facetapp/sdk';

const auth = oauthBrowser({
	slug: 'brw-checkout',
	redirectUri: 'http://localhost:5173/auth/callback',
	baseUrl: 'https://facet.localhost:3443'
});
const facet = createFacetClient({ baseUrl: 'https://facet.localhost:3443', auth });

const gate = await facet.assistant(); // { access, configured, token_budget, name }
if (!gate.access) {
	// Le chat afficherait son panneau de refus. Masquez plutôt le lanceur.
}
```

`token_budget` vaut `null` quand le budget est illimité.

## Étapes

### 1. Installer le package

```sh
pnpm add @facetapp/chat
```

L’import enregistre deux custom elements et exporte la façade
`FacetAssistant`. Le bundle est prêt pour le navigateur : `dist/index.js`
embarque toutes ses dépendances d’exécution, Svelte compris. Votre projet
n’a besoin d’aucun plugin Svelte ni d’aucune configuration de bundler.
Chargez-le avec n’importe quel bundler (`vite build`, `esbuild`, `rollup`) ou
importez-le directement depuis une page statique :

```html
<script type="module">
	import { FacetAssistant } from '/node_modules/@facetapp/chat/dist/index.js';
</script>
```

Une dépendance reste externe : `mermaid`. C’est un import dynamique paresseux,
donc un projet qui n’installe pas `mermaid` charge quand même le chat et rend
les blocs `mermaid` en code brut (voir « Éléments et thème »).

### 2. Passer un fetch authentifié

Le package ne touche jamais aux tokens. Vous passez un `fetch` qui ajoute vos
en-têtes d’authentification, et chaque appel du driver passe par lui :

```js
async function hostFetch(input, init = {}) {
	const token = await getAppToken(); // votre token d’app OAuth (lié par DPoP)
	return fetch(input, {
		...init,
		headers: {
			...init.headers,
			Authorization: `DPoP ${token}`,
			DPoP: await makeDpopProof(input, init), // une preuve par requête
			'X-Requested-With': 'XMLHttpRequest' // l’en-tête CSRF de Facet
		}
	});
}
```

`getAppToken` et `makeDpopProof` restent à votre charge — voir
[Liaison des tokens par DPoP](/fr/build/apps/connect/dpop/) pour le contrat de
preuve. La preuve doit couvrir la méthode et l’URL de la requête. Un token
émis sans preuve DPoP est un token bearer ; envoyez-le sous
`Authorization: Bearer <token>` sans en-tête `DPoP`.

`X-Requested-With` doit accompagner chaque appel qui change l’état. Facet
refuse POST/PATCH sans lui avec `403`. Le driver envoie POST pour create,
stream, cancel et record, et PATCH pour archive.

### 3. Ouvrir la fenêtre flottante

```js
import { FacetAssistant } from '@facetapp/chat';

FacetAssistant.open({
	baseUrl: 'https://facet.localhost:3443',
	fetch: hostFetch,
	appId: '06H1FQF7NGDJJKSNHXPYT6627M', // l’id du document d’app brw-checkout
	locale: 'fr',
	bubble: true
});
```

Le premier appel enregistre la configuration et affiche la fenêtre, ancrée en
bas à droite. `bubble: true` affiche un bouton lanceur rond tant que la
fenêtre est fermée. Cet exemple sélectionne l’interface française avec
`locale: 'fr'`. Cette option ne change pas le `language` du prompt.
`FacetAssistant.close()` la masque ;
`FacetAssistant.destroy()` retire chaque montage et efface l’état enregistré.

### 4. Ou monter dans la page

```js
FacetAssistant.mount('#chat-root', {
	baseUrl: 'https://facet.localhost:3443',
	fetch: hostFetch,
	appId: '06H1FQF7NGDJJKSNHXPYT6627M',
	locale: 'fr'
});
```

Le panneau remplit `#chat-root` ; votre CSS contrôle la mise en page. Rien ne
persiste : `close()` masque le panneau pour la session seulement.

Un seul chat tourne à la fois. `open()` active la fenêtre ; `mount()` active
le panneau dans la page. Activer l’un retire l’autre, si bien qu’il n’y a
jamais de second flux d’événements.

### 5. Configurer le montage

La configuration de la façade, l’argument de `open()` / `mount()`, et les
propriétés des éléments portent les mêmes champs :

| Option | Type | Défaut | Objectif |
| --- | --- | --- | --- |
| `baseUrl` | `string` | — | Origine Facet, avec un préfixe de chemin facultatif, pour le driver HTTP. Requis. |
| `fetch` | `typeof fetch` | global `fetch` | Votre fetch authentifié — étape 2. |
| `appId` | `string` | — | L’id `app.App` auquel cet assistant est attaché. Pilote le filtre du rail. |
| `language` | `string` | — | Tag BCP-47. Incorporé au prompt du backend. |
| `locale` | `'en' \| 'fr'` | `'en'` | Langue de l’interface pour les catalogues intégrés. |
| `messages` | `ChatMessagesOverrides` | catalogue sélectionné | Remplacements de textes. Les clés absentes utilisent la langue sélectionnée. |
| `name` | `string` | `'Assistant'` | Nom affiché dans l’en-tête de la fenêtre et les en-têtes des tours. |
| `driver` | `AssistantDriver` | `HttpAssistantDriver` | Remplacement du transport — voir l’exemple ci-dessous. |
| `tokens` | `Record<string, string>` | — | Remplacements des tokens `--facet-*`, posés sur les éléments montés. |
| `bubble` | `boolean` | `false` | Montage flottant seulement : le lanceur tant que la fenêtre est fermée. |

## Explication

### Ce que le package gère

Le chat se limite à une app. Le rail des conversations liste avec les filtres
`context.kind__eq=app` et `context.app_id__eq`. Les nouvelles conversations
passent par `POST /Api/assistant/app/conversations`. Le backend construit le
contexte de la conversation à partir de l’appelant authentifié ; le corps ne
porte que la langue.

L’option `language` n’est lue qu’une fois, à la création de la conversation,
et incorporée au prompt système. Un tour ultérieur ne peut pas la changer : la
route de stream ignore un champ `language` par tour. Pour changer de langue,
ouvrez une nouvelle conversation avec la nouvelle `language`.

Utilisez `locale: 'fr'` pour afficher l’interface française intégrée. La valeur
par défaut est `locale: 'en'`. L’option `messages` remplace des textes dans le
catalogue sélectionné. Ni `locale` ni `messages` ne modifie le `language` du backend.

Le streaming passe par des server-sent events (SSE) : une trame `meta`, puis
des trames `chunk`, puis `done`, `error` ou `cancelled`. Chaque appel d’outil
est affiché, y compris les appels que le backend a refusés avant exécution. Un
appel refusé affiche une barre d’erreur, si bien qu’aucun appel n’est
invisible.

Les états de refus et de budget sont intégrés. Un `403` à la création de
conversation masque la zone de saisie. Avec `locale: 'fr'`, le panneau affiche
« Assistant indisponible ». Le catalogue anglais affiche « Assistant unavailable ».
Un `429` sur le flux affiche l’avis de budget sur le tour.

### Éléments et thème

L’import du package enregistre `<facet-assistant>` (panneau dans la page) et
`<facet-assistant-window>` (fenêtre flottante). Utilisez les éléments
directement quand vous voulez un contrôle total. Le thème traverse la
frontière du shadow DOM sous forme de propriétés personnalisées CSS ; chaque
token porte le préfixe `--facet-*` :

```css
facet-assistant {
	--facet-accent: #008f79;
}
```

Les diagrammes Mermaid sont une peer dependency facultative. Installez
`mermaid` dans le projet hôte, et les blocs `mermaid` délimités se rendent en
diagrammes ; sans lui, ils se rendent en blocs de code.

## Exemple

Le package livre un driver réel et un mock scripté. Cet exemple diffuse un
tour contre le mock, sans backend :

```ts
import { createMockAssistant, FacetAssistant } from '@facetapp/chat';

const driver = createMockAssistant(); // en mémoire, réponses scriptées

const conversation = await driver.createAppConversation({ language: 'en-GB' });
for await (const event of driver.streamAsk(conversation.id, { content: 'List active bookings' })) {
	console.log(event); // meta → chunk* → done | error | cancelled
}

// Remettez le mock à la façade pour styliser et tester l’interface sans backend.
FacetAssistant.open({ baseUrl: 'https://facet.localhost:3443', driver, appId: '06H1FQF7NGDJJKSNHXPYT6627M', locale: 'fr' });
```

Avec un vrai backend, construisez le driver HTTP avec votre fetch
authentifié et passez-le de la même façon :

```ts
import { HttpAssistantDriver } from '@facetapp/chat';

const driver = new HttpAssistantDriver('https://facet.localhost:3443', hostFetch);
```

## Dépannage

**Le chat affiche le panneau « Assistant indisponible ».**

Le drapeau de l’app est éteint, le rôle manque du canal `assistant`, ou
l’appelant n’est pas attaché à une app. Vérifiez `await facet.assistant()` —
le champ `access` reflète le même contrôle. Sur l’instance de dev
Brightwater, l’app `brw-checkout` est livrée avec `assistant_enabled: false` ;
sa création de conversation répond `403` avec
`{"error":"You do not have access to the app assistant"}`.

**Chaque POST répond `403`.**

Votre fetch omet `X-Requested-With`. Facet refuse POST/PATCH sans lui.

**Les tours échouent aussitôt.**

Votre fetch omet l’en-tête `Authorization` ou la preuve `DPoP`. Un échec DPoP
répond `401` sans détail sur le contrôle qui a échoué.

**Le compteur d’usage n’apparaît jamais.**

L’appelant a un budget illimité. Le compteur n’apparaît que pour un budget
fini. `GET /Api/assistant/usage` répond
`{total, estimated_total, budget, window_start, window_days}` — un `budget`
de `null` signifie illimité.

## Voir aussi

- [Le SDK TypeScript](/fr/build/apps/data/sdk/) — le contrôle
  `facet.assistant()`.
- [Liaison des tokens par DPoP](/fr/build/apps/connect/dpop/) — le schéma de
  tokens et le contrat de preuve.
- [Le fonctionnement des apps sur Facet](/fr/build/apps/how-apps-work/) —
  l’attachement à une app et le plafond de grants sur les appels d’outils.
- [Gouverner l’assistant](/fr/admin/assistant/govern/) — budgets, noms et
  instructions dans l’app principale.
- Internes sur GitHub :
  [packages/chat/README.md](https://github.com/wearefacet/facet/blob/master/packages/chat/README.md).
- [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/)
