---
title: Ce que les apps peuvent atteindre
description: Définissez ce qu’une app peut tenter avec des grants, et voyez comment le grant et le rôle limitent ensemble chaque requête.
type: how-to
audience: [admin]
features: [RBC-08, FE-12]
verified_at: eee55a2
sidebar:
  order: 0
---

Jo, développeuse indépendante, construit l’app de check-out de Brightwater
pour l’entrepôt. Elle liste les réservations du jour et marque les articles
sortis puis rentrés. Ravi la laisse lire les réservations et modifier les
articles — et rien d’autre, ni noms de clients, ni prix. Deux réglages
appliquent cette limite : un **grant** nomme ce que l’app peut tenter, et le rôle
avec lequel elle se connecte borne ce qu’elle peut voir et changer. Les deux
bornes s’appliquent ensemble à chaque requête.

Une app externe obtient l’accès par un document d’enregistrement. Cette page
montre comment vous réglez et changez ces bornes. Le modèle qui les
sous-tend est présenté sur
[Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/).

## Quand l’utiliser

- Vous enregistrez une app et devez limiter son périmètre.
- Une app a besoin de plus ou moins d’accès.
- Vous devez couper une app rapidement.

## Avant de commencer

- **Le droit.** Il vous faut le droit `update` sur les documents `app.App`.
  Les rôles `admin` et `editor` créés par l’initialisation le portent.
- **Le modèle.** Lisez
  [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/)
  pour le modèle derrière cette page.

## Étapes

### 1. Créer l’app

Ouvrez **Configurer → Applications** et lancez l’assistant. Choisissez un
préréglage. Les apps publiques et confidentielles utilisent l’écran de
consentement du navigateur. Une app confidentielle peut aussi agir avec une
clé d’API. L’étape de configuration recueille le nom, les origines de
connexion et les adresses de redirection.

<!-- screenshot: configure-apps-wizard-permissions -->

### 2. Régler les grants

L’étape Autorisations — ou l’onglet Grants d’une app existante — liste
chaque doctype par domaine. Donnez un niveau d’accès par doctype :

| Niveau | Actions accordées |
| --- | --- |
| Aucun | aucune entrée |
| Lecture | `read` |
| Écriture | `read` + `write` — `write` couvre create et update |
| Complet | `read` + `write` + `delete` |

Les actions nommées que le doctype déclare apparaissent comme interrupteurs
supplémentaires dès que le niveau dépasse Aucun. Un doctype enfant hérite
du niveau de son parent dans l’éditeur ; l’enregistrement écrit une entrée
explicite pour lui.

:::note[Les cibles sont concrètes]
Un grant nomme un seul doctype, par exemple `crm.Contact`. Les
cibles avec joker sont refusées. Une app qui rend des libellés ou des
définitions a besoin d’un grant de lecture explicite sur
`core.DocType`, ou elle code les valeurs en dur.
:::

L’app de check-out de Brightwater porte ces grants :

```json
{
  "grants": [
    {"target": "rentals.Booking", "actions": [{"name": "read", "required": true}]},
    {"target": "rentals.BookingLine", "actions": [{"name": "read", "required": true}]},
    {"target": "equipment.Item", "actions": [{"name": "read", "required": true}, {"name": "write", "required": true}]}
  ]
}
```

L’app lit les réservations du jour et leurs lignes, et lit et écrit les
articles. Elle ne peut atteindre ni sociétés, ni contacts, ni aucun autre
doctype.

### 3. Épingler le rôle de service (apps confidentielles avec une clé d’API)

Pour une app confidentielle qui utilise une clé d’API, le compte de service
agit avec une identité machine. Choisissez son unique rôle à l’étape
Autorisations. L’éditeur avertit quand le rôle manque d’une action de grant
requise, par exemple `missing: update on fin.Invoice`.
L’avertissement ne bloque pas l’enregistrement ; la vraie vérification
tourne à chaque requête. Le rôle doit lister `api` dans ses canaux de
connectivité, sinon l’émission de clé refuse.

### 4. Publier et émettre les identifiants

Publier met le statut de l’app à `active`. Les apps publiques et
confidentielles reçoivent leur client id et se connectent par l’écran de
consentement du navigateur. Pour une app confidentielle, vous pouvez aussi
émettre une clé d’API ; la clé brute s’affiche une seule fois.

### 5. Changer ou révoquer

Modifiez les grants dans l’onglet Grants, ou désactivez l’app. Facet
relit le document de l’app à chaque requête, si bien qu’un changement
s’applique à la requête suivante. Il n’est pas nécessaire de réémettre les identifiants.

## Explication

### Deux bornes, pas une

Le grant est le plafond : il nomme les chemins de doctypes et les
actions que l’app peut tenter. Le rôle décide de ce qui existe à accorder :
Facet ne garde que les actions que le rôle donne aussi. Les périmètres de
lignes du rôle s’appliquent inchangés à l’intérieur des chemins accordés.
Un grant n’élargit jamais un filtre de lignes.

### La pré-vérification des grants

Chaque endpoint de lecture, d’écriture et d’action exécute d’abord la
pré-vérification des grants. Une combinaison de domaine, de chemin et
d’action qu’aucun grant ne nomme est refusée. Toutes les requêtes d’une
app sans grant sont refusées — le refus par défaut.

### Le périmètre effectif est recalculé à chaque requête

Le token ne porte jamais le grant. Facet recharge le document de l’app
et recalcule l’intersection à chaque requête. Si vous resserrez un grant,
la requête suivante utilise la limite plus restrictive.

### Ce que l’app ne peut pas atteindre

Le périmètre effectif ne liste que des chemins de doctypes concrets. Une
ligne de rôle avec joker ne s’applique qu’aux doctypes accordés. Les
requêtes vers un doctype qu’aucun grant ne nomme reçoivent les mêmes refus
que celles d’un rôle sans lecture. Par exemple, un token d’app ne peut pas lire `core.DocType` tant
qu’un grant ne le nomme pas.

### Tokens, clés et consentement

- Un token d’app (`typ: "app"`) utilise le flux de code d’autorisation
  OAuth avec PKCE et DPoP. Les apps publiques et confidentielles utilisent
  toutes les deux ce flux dans le navigateur. L’écran de consentement est
  toujours affiché, et le compte qui autorise élit exactement un rôle pour
  l’app.
- Seule une app confidentielle peut posséder une clé d’API (le canal
  `app_api_key`). Elle authentifie le compte de service de l’app. La
  vérification contrôle aussi l’app : une clé pour une app en brouillon ou
  désactivée reçoit le `401` uniforme. Le droit effectif est l’intersection
  des grants et du rôle épinglé, calculée à chaque requête.

### L’attribution dans les journaux

Chaque mutation effectuée via un canal d’app enregistre l’id de l’app, et
la liste d’audit filtre par lui. Les événements de connexion portent l’id de
l’app pour les sessions d’app. Les refus à la pré-vérification sont
enregistrés dans le journal des connexions — voir
[Voir qui a fait quoi](/fr/admin/history/audit/).

## Les actions de grant

`required: true` signifie que le rôle doit accorder l’action, sinon le rôle
est inutilisable pour l’app. `required: false` signifie que Facet inclut
l’action seulement quand le rôle l’accorde. L’absence de cet indicateur ne rejette jamais
le rôle.

## Dépannage

### Chaque route répond `401` avec une clé valable

Le rôle de service ne couvre plus chaque action requise. Le journal du
serveur nomme les actions manquantes, par exemple
`update on fin.Invoice`. Élargissez le rôle ou rendez l’action facultative.

### Un appel répond `403` pour un doctype que l’app atteignait avant

Le grant a été resserré ou retiré. La requête suivante applique le
changement.

### L’app ne peut pas lire les libellés ou les définitions

Accordez `read` sur `core.DocType`, ou codez les valeurs en dur dans l’app.

### La connexion échoue après une édition de rôle

Une action de grant requise manque sur le rôle élu. Vérifiez
l’avertissement dans l’onglet Grants de l’app.

## Voir aussi

- [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/) —
  le concept.
- [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/) —
  le côté rôle de l’intersection.
- [Clés d’API](/fr/admin/apps-access/api-keys/) — le canal des clés.
- [Voir qui a fait quoi](/fr/admin/history/audit/) — l’attribution des apps
  dans le journal.
- Internes sur GitHub :
  [app-system.md](https://github.com/wearefacet/facet/blob/master/doc/backend/app-system.md).
