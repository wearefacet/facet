---
title: Gouverner l’assistant
description: Décidez qui peut ouvrir l’assistant, plafonnez la dépense de tokens de chaque compte et consultez ce qu’il a changé.
type: how-to
audience: [admin]
features: [AI-08, AI-07]
verified_at: eee55a2
sidebar:
  order: 1
---

L’assistant peut lire et modifier des documents au nom d’un membre. C’est utile, et c’est exactement pourquoi vous le gouvernez. L’assistant agit avec les droits du compte qui l’utilise. Il ne porte aucune permission propre. Un administrateur décide qui peut l’ouvrir, combien chaque compte peut dépenser, et comment il s’appelle.

## Quand l’utiliser

- Vous devez activer l’assistant pour certains rôles et le désactiver pour d’autres.
- Vous devez plafonner ce que chaque compte peut dépenser en tokens.
- Vous voulez répondre à « qu’a changé l’assistant ? » à partir du journal d’audit.

## Avant de commencer

- **Les rôles.** Ils portent l’interrupteur et le budget — voir [Rôles et permissions](/fr/admin/people/roles-and-permissions/).
- **Un modèle connecté.** L’interrupteur de rôle et le budget décident qui peut essayer ; la connexion décide si un tour peut réussir — voir [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/).

## Étapes

### 1. Ouvrir l’assistant à un rôle

La liste `connectivity` du rôle doit porter le canal `assistant`. Dans l’onglet Détails du rôle, c’est l’interrupteur **Accès à l’assistant de l’espace de travail** :

```json
{
  "name": "analyst",
  "connectivity": ["assistant"],
  "assistant_token_budget": 500000
}
```

Ce contenu de rôle ouvre l’assistant aux comptes qui le portent, et les plafonne à 500 000 tokens sur une fenêtre glissante de 30 jours. Le contrôle s’effectue à chaque requête et lit le rôle en direct. Si vous retirez le canal du rôle, l’accès est refusé à la requête suivante.

### 2. Régler le budget de tokens

`assistant_token_budget` est un entier sur le rôle. Vide signifie illimité. Un budget de `0` signifie aucun token : le compte porte le canal, et chaque tour est refusé.

Le budget effectif d’un compte est le plus grand budget parmi les rôles qu’il porte et qui activent l’assistant. Si l’un de ces rôles est illimité, le compte est illimité.

| Rôle | `connectivity` | `assistant_token_budget` |
| --- | --- | --- |
| `analyst` | `["assistant"]` | `500000` |
| `editor` | `["assistant"]` | null |

Un compte qui porte les deux rôles est illimité. Un compte qui ne porte que `analyst` reçoit 500 000 tokens. Quand le total sur la fenêtre glissante atteint le budget, le tour suivant répond `429`.

:::tip
Chaque appelant peut lire son propre compteur sur `GET /Api/assistant/usage`. La réponse porte le total glissant, le budget effectif et le début de la fenêtre.
:::

### 3. Nommer l’assistant et écrire les instructions de votre organisation

Ouvrez **Configurer → Plateforme → Paramètres** et réglez :

- `assistant.name` — le nom affiché sur chaque surface de l’assistant. Défaut : `Assistant`.
- `assistant.system_prompt` — les instructions personnalisées. Facet les fige dans chaque nouvelle conversation sous un en-tête `## Custom instructions`.

Ou réglez les deux par l’API :

```sh
curl -k -X PATCH -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{"assistant": {"name": "Atlas", "system_prompt": "Answer in short sentences. Name the document you base each answer on."}}' \
  "$(facet-cli host)/Api/core/SystemSettings/settings"
```

:::note[Les instructions s’appliquent aux nouvelles conversations]
Une conversation fige son prompt à la création. Un changement de paramètres ne
réécrit pas les conversations existantes. En revanche, un changement de modèle
ou d’endpoint s’applique aux conversations existantes dès leur tour suivant.
:::

### 4. Régler le comportement des outils

`assistant.auto_execute_tools` sur le document de paramètres contrôle l’exécution des outils. Le défaut `true` exécute automatiquement les appels d’outils enregistrés. Mettez-le à `false` pour désactiver l’exécution automatique.

La connexion au modèle repose sur le même document — voir [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/) pour l’endpoint, la clé, le modèle et les paramètres d’échantillonnage.

### 5. Gouverner l’assistant dans une app

Une surface d’app exige deux interrupteurs activés en même temps :

- le champ `assistant_enabled` de l’app, désactivé par défaut, et
- le canal `assistant` du rôle actif.

Facet vérifie les deux à chaque message. Si la ligne de l’app est absente, l’accès est refusé par défaut. L’app peut aussi porter `assistant_prompt` avec des instructions propres à l’app, qui n’atteignent que les nouvelles conversations.

Aucun type d’app n’est exclu : une app confidentielle peut activer l’assistant comme toute autre app. Le contrôle vérifie l’indicateur et le token de l’appelant ; il ne vérifie jamais le type de client de l’app.

## Comment les contrôles décident

Deux contrôles déterminent la disponibilité :

1. **Le contrôle du rôle.** La liste `connectivity` du rôle actif porte `assistant`. Facet lit le contenu du rôle en direct, à chaque requête.
2. **Le contrôle de l’app**, pour les conversations d’app. La ligne de l’app est en direct, l’indicateur est activé, et le token nomme cette app. Facet relit l’app à chaque message.

Les requêtes sans identifiant sont refusées. Le principal anonyme n’ouvre jamais l’assistant.

## Le registre de consommation

Chaque tour en streaming d’un compte facturable écrit une ligne de registre : le modèle, les tokens d’entrée et de sortie, et si le décompte est une estimation. Le contrôle de limite s’effectue avant chaque tour. Il compare le total glissant de 30 jours au budget effectif. Un budget illimité saute le contrôle.

La rétention du registre se règle avec la clé de configuration `assistant.usage_retention_days`. Le défaut `0` garde chaque ligne. Si vous fixez une fenêtre, gardez-la à 31 jours ou plus, pour que la purge ne puisse pas effacer des lignes que le contrôle de budget lit encore. Les budgets limitent chaque compte ; ils ne se mettent pas en commun entre comptes, et ils comptent des tokens, pas de l’argent.

## L’assistant agit en votre nom

Chaque appel d’outil hérite de l’identité de l’appelant : le rôle élu, les périmètres de lignes, les étiquettes de champs, et le grant de l’app lorsqu’il s’applique. Un document que l’appelant ne peut pas lire est invisible pour l’assistant. Voir [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) pour le modèle de limites, et [L’IA et les permissions en détail](/fr/admin/under-the-hood/ai-and-permissions/) pour la mécanique.

Les changements effectués par l’assistant sont auditables. Une écriture de document faite par l’assistant enregistre l’appelant comme acteur, et les métadonnées de cause la marquent comme travail de l’assistant. Trouvez ces lignes dans le journal d’audit — voir [Voir qui a fait quoi](/fr/admin/history/audit/).

## Dépannage

### Un membre ne voit pas l’assistant

La liste des canaux du rôle actif ne contient pas `assistant`. Vérifiez le rôle élu : un seul rôle est actif par requête, et les rôles ne fusionnent jamais.

### Chaque tour répond `429`

Le compte a dépassé son budget sur la fenêtre glissante. Augmentez le budget
d’un rôle, ou attendez que l’ancienne consommation ne soit plus comptée dans la
fenêtre de 30 jours.

### Les nouvelles instructions ne s’appliquent pas

La conversation précède le changement. Démarrez une nouvelle conversation.

### Un chat d’app répond `403`

L’indicateur de l’app, l’app du token, ou le canal du rôle manque.

### Le nom n’a pas changé

Vérifiez que le document de paramètres s’est enregistré. Le droit d’écriture par défaut est réservé aux administrateurs.

## Voir aussi

- [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/) — la connexion derrière les contrôles.
- [Demander à l’assistant](/fr/use/assistant/) — la surface de l’espace de travail.
- [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) — le modèle de limites.
- [Rôles et permissions](/fr/admin/people/roles-and-permissions/) — où se trouve `connectivity`.
- [Contrôler ce que les apps peuvent atteindre](/fr/admin/apps-access/app-grants/) — les interrupteurs côté app.
- [L’IA et les permissions en détail](/fr/admin/under-the-hood/ai-and-permissions/) — un niveau plus détaillé : comment les vérifications s’effectuent.
- Internes sur GitHub : [assistant.md](https://github.com/wearefacet/facet/blob/master/doc/backend/assistant.md), [system-settings.md](https://github.com/wearefacet/facet/blob/master/doc/backend/system-settings.md).
