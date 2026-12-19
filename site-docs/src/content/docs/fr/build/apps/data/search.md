---
title: Rechercher depuis une app
description: Trouvez des documents de plusieurs doctypes avec un seul appel de recherche classé, limité aux libellés.
type: how-to
audience: [developer]
features: [DOC-06]
verified_at: eee55a2
sidebar:
  order: 2
---

La recherche répond à un terme par une réponse classée unique. Elle lit
chaque doctype interrogeable que l’identifiant a le droit de lire, dans un
seul domaine ou sur toute l’app. Elle ne renvoie que des libellés,
jamais le contenu des documents. C’est cet endpoint qu’appelle la palette de
commandes de Facet ; votre app peut l’appeler aussi.

> **Pour les agents :** `GET /Api/<domain>/search?q=<term>` (un domaine) ou
> `GET /Api/search?q=<term>` (toute l’app). Un seul paramètre `q` ; un terme de
> moins de 2 caractères répond `200` avec un résultat vide, jamais une erreur.
> Les correspondances arrivent groupées par doctype, dans l’ordre du
> classement ; chacune porte `id`, `display_name`, `rank`, `root_doctype`,
> `root_id`, `root_display_name`, `child_label` — des libellés seulement, pas
> de contenu. Récupérez le document par `root_id` (ou `id`) pour lire le
> contenu. Forme QUERY : `-X QUERY` avec `{"q": "<term>"}` dans un corps JSON ;
> tout paramètre ajouté à l’URL répond `422`.

## Quand l’utiliser

Utilisez la recherche quand :

- Vous construisez un sélecteur sur le modèle de la palette de commandes, ou
  une boîte de recherche globale.
- Vous voulez des documents de plusieurs doctypes à partir d’un seul terme.
- Vous devez trouver des documents sans connaître d’avance leur doctype.

Pour filtrer un doctype connu, passez par les filtres de liste — voir
[Utiliser l’API REST](/fr/build/apps/data/rest-api/).

## Avant de commencer

- Un identifiant avec un grant de lecture sur les doctypes que vous
  voulez trouver. Un doctype sans grant de lecture ne contribue rien à
  la réponse.
- Tous les doctypes que l’identifiant peut lire participent à la recherche. Le
  modèle `search` de la définition détermine le texte comparé ; sans modèle,
  le doctype est trouvé par le libellé du document.
- Sur l’API de liste brute, un doctype sans modèle reste trouvable par son
  libellé via le simple filtre `search` — voir
  [Utiliser l’API REST](/fr/build/apps/data/rest-api/).

Les exemples utilisent une instance de dev à l’adresse
`https://facet.localhost:3443` avec les données Brightwater Rentals chargées.
La réponse ci-dessous utilise des valeurs fictives, pas une sortie capturée.
Créez et stockez une clé API — voir
[Utiliser l’API REST](/fr/build/apps/data/rest-api/) pour la connexion et le
stockage — et gardez-la dans une variable :

## Étapes

### 1. Choisissez le périmètre

Deux routes existent, chacune avec une forme GET et une forme QUERY :

| Route | Périmètre |
| --- | --- |
| `GET /Api/clients/search` | Un domaine. |
| `GET /Api/search` | Toute l’app. |

La route sur toute l’app exécute une requête par groupe de stockage et
fusionne les résultats par rang. Un domaine inconnu répond `404`. Un domaine
de brouillon répond `200` avec un résultat vide et reste exclu de la route
sur toute l’app :

```sh
curl -sk -H "Authorization: Bearer $NADIA_KEY" \
  'https://facet.localhost:3443/Api/clients/search?q=Lumière'

curl -sk -H "Authorization: Bearer $NADIA_KEY" \
  'https://facet.localhost:3443/Api/search?q=Lumière'
```

### 2. Envoyez le terme

Un seul paramètre existe : `q`. Un terme de moins de 2 caractères après
suppression des espaces, ou un terme absent, répond `200` avec un résultat
vide — jamais une erreur. Appliquez la même règle côté client avant d’appeler.

La forme `QUERY` porte `q` dans un corps JSON uniquement :

```sh
curl -sk -X QUERY 'https://facet.localhost:3443/Api/clients/search' \
  -H "Authorization: Bearer $NADIA_KEY" \
  -H 'Content-Type: application/json' \
  -d '{ "q": "Lumière" }'
```

Tout paramètre ajouté à l’URL d’une requête `QUERY` répond `422`. Un corps
avec un `Content-Type` non JSON répond `415`.

### 3. Lisez la réponse

La route sur toute l’app renvoie des groupes par doctype. Cet exemple montre
la forme de la réponse avec des valeurs fictives, pas des correspondances
capturées. Il contient une correspondance fictive, donc `meta.count`
vaut 1 :

```json
{
  "data": [
    {
      "domain": "<domain>",
      "doctype": "<doctype>",
      "hits": [
        {
          "id": "<hit_id>",
          "display_name": "<display_name>",
          "rank": "<rank>",
          "root_doctype": "<root_doctype>",
          "root_id": "<root_id>",
          "root_display_name": "<root_display_name>",
          "child_label": "<child_label_or_null>"
        }
      ]
    }
  ],
  "meta": { "q": "Lumière", "count": 1, "scope": "app" }
}
```

| Champ | Signification |
| --- | --- |
| `id`, `display_name` | La ligne trouvée : son id et son libellé. |
| `rank` | Score de correspondance ; le serveur trie les correspondances selon ce score, par ordre décroissant. |
| `root_doctype`, `root_id`, `root_display_name` | Le document racine auquel la correspondance se rattache. |
| `child_label` | Le libellé propre de l’enfant trouvé sur une correspondance enfant ; `null` sur une correspondance racine. |
| `meta.q` | Le terme tel que reçu. |
| `meta.count` | Le nombre de correspondances dans la réponse. |
| `meta.scope` | `domain` ou `app`. |

Chaque correspondance se rattache à un document racine. Une correspondance
sur un doctype racine se rattache à elle-même. Une correspondance sur un
enfant en composition se rattache à la racine de l’agrégat, pour que l’app
puisse ouvrir la page derrière la correspondance. Quand plusieurs
correspondances partagent une racine, regroupez-les côté client et utilisez
l’enfant le mieux classé comme sous-titre.

Seuls les doctypes avec un grant de lecture contribuent. Une
correspondance enfant disparaît quand sa racine est illisible, supprimée, ou
quand la chaîne casse. Le client ne reçoit rien que l’identifiant ne puisse
ouvrir. Tom ne voit que ses cinq sociétés ; une recherche qui trouverait une
autre société répond sans elle.

Les plafonds sont des constantes du serveur, pas des paramètres de requête :

| Constante | Valeur | Rôle |
| --- | --- | --- |
| `MIN_TERM_LENGTH` | 2 | Les termes plus courts répondent vide. |
| `PER_DOCTYPE_CAP` | 5 | Correspondances par groupe de doctype. |
| `OVERALL_CAP` | 25 | Correspondances dans la réponse. |
| `MAX_COMPOSITION_DEPTH` | 8 | Limite de la remontée de l’enfant vers la racine. |

### 4. Récupérez les documents

Les correspondances portent des libellés, jamais le contenu. Récupérez le
contenu avec une lecture de document sur `root_id`. Pour une correspondance
racine, `root_id` vaut `id`. Pour une racine Company, remplacez `<company_id>`
par cette valeur :

```sh
curl -sk -H "Authorization: Bearer $NADIA_KEY" \
  'https://facet.localhost:3443/Api/clients/Company/<company_id>'
```

Voir [Utiliser l’API REST](/fr/build/apps/data/rest-api/) pour l’enveloppe de
document.

## Exemple

Un seul appel produit les libellés d’une boîte de recherche :

```ts
const response = await fetch('https://facet.localhost:3443/Api/search?q=Lumière', {
	headers: { Authorization: `Bearer ${process.env.FACET_API_KEY}` }
});
if (!response.ok) throw new Error(`search failed: ${response.status}`);

const { data } = await response.json();
for (const group of data) {
	for (const hit of group.hits) {
		console.log(hit.root_display_name, hit.rank);
	}
}
```

## Dépannage

**Résultats vides pour un terme pourtant présent.**

Quatre causes donnent un résultat vide, jamais une erreur : le doctype n’a ni
corpus ni libellé (il ne déclare ni modèle `search` ni modèle `display_name`) ;
le terme fait moins de 2 caractères après suppression des espaces ; les lignes
sont supprimées ; ou l’identifiant ne porte aucun grant de lecture sur le doctype.

**La recherche sur toute l’app manque un domaine entier.**

Un domaine de brouillon reste exclu de la route sur toute l’app. Un appel
limité à un domaine de brouillon répond aussi vide.

**Un domaine inconnu répond `404`.**

La route vérifie le domaine avant d’interroger. Le `404` ne divulgue rien.

**Les correspondances ne portent aucun contenu.**

C’est voulu : des libellés seulement. Récupérez chaque document par
`root_id` ou `id` (étape 4).

## Voir aussi

- [Utiliser l’API REST](/fr/build/apps/data/rest-api/) — les filtres de liste pour un
  seul doctype.
- [Outils pour agents](/fr/build/apps/agents/agent-tools/) — l’outil `search_documents`
  pour les agents.
- Internes sur GitHub :
  [search.md](https://github.com/wearefacet/facet/blob/master/doc/backend/search.md).
