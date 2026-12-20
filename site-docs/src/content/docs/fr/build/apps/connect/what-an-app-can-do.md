---
type: explanation
title: "Apps : grants ∩ rôles"
description: Découvrez comment une app agit avec l’intersection de son grant et du rôle élu de l’utilisateur.
audience: [developer, admin]
features: [RBC-08]
sidebar:
  order: 6
verified_at: f1881aa
---

Une app qui connecte un utilisateur n’agit jamais avec tous les droits de cet
utilisateur. Elle agit avec l’intersection du grant et du rôle élu.
Lisez cette page pour voir ce que chaque côté apporte.

## Explication

<!-- d2
signin: "User signs in to the app" {class: external}
consent: "Consent screen is always shown"
role: "User elects one role"
grant: "App grant stored on the app document" {class: store}
scope: "Intersection of grant and elected role"
enforcers: "Enforcers apply the effective scope"

signin -> consent
consent -> role
role -> scope
grant -> scope
scope -> enforcers
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/31157b28-light.svg" alt="User signs in to the app" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/31157b28-dark.svg" alt="User signs in to the app" loading="lazy" />
</div>

Une app est un document du doctype `app.App`. Son enregistrement porte un
grant. Le grant fixe le maximum de ce que l’app pourra jamais faire, pour
chaque utilisateur.

| Élément d’une entrée de grant | Contenu |
| --- | --- |
| `target` | un chemin de doctype concret, comme `crm.Contact` ; les cibles génériques sont refusées |
| action `name` | `read`, `write`, `delete`, ou une action nommée ; `write` se décompose en `create` et `update` |
| action `required` | si `required` vaut `true`, un rôle qui n’a pas l’action ne peut pas utiliser l’app |

À la connexion, l’utilisateur élit un rôle sur l’écran de consentement. Cet
écran s’affiche toujours, même si l’utilisateur s’est déjà connecté. Facet
calcule ensuite le périmètre effectif. L’app ne peut tenter que ce qui se
trouve dans les deux ensembles.

**Le grant limite même les utilisateurs puissants.** Un rôle admin
atteint tous les doctypes. Par l’app, ce même admin n’atteint que ce que
le grant nomme. Le grant est un plafond ; il n’élargit jamais un rôle.

**Un changement de grant s’applique à l’appel suivant.** Facet relit le
grant à chaque requête, depuis le document d’app courant. Un changement
s’applique donc à la requête suivante, sans nouveau token. Aucun token ne met
le grant en cache.

**Les périmètres de lignes sont conservés.** Si le rôle élu limite les
lectures à `$mine`, l’app garde cette limite. Le grant restreint les
doctypes et les actions qu’une requête peut tenter. Il n’assouplit jamais un
filtre de lignes.

**Apps backend.** Une app backend n’a pas de connexion utilisateur. Elle
détient une clé d’API et un compte de service avec un seul rôle épinglé. Son périmètre est la même intersection :
le grant et le rôle épinglé.

**Une app ne peut pas élargir son propre grant.** Le hook de mise à jour
sur `app.App` refuse un patch venant d’un appelant limité à l’app. Le patch ne
peut pas changer `grants`, le rôle de service ni le compte de service. Les
opérateurs gardent tous les droits d’édition.

**Les notifications conservent leur origine.** Chaque notification produite
par une app enregistre l’app. Le destinataire voit le nom de l’app dans la
ligne, et l’app liste ses propres notifications avec
`GET /Api/notifications?app=<id>`.

:::tip
Quand toutes les routes répondent `401` avec une clé valide, lisez le journal
du serveur. Une ligne d’avertissement nomme le rôle, l’app, la clé et les
actions manquantes. Élargissez ensuite le rôle, ou resserrez le grant.
:::

**Le compromis découle de la conception.** La même app peut marcher pour un
utilisateur et échouer pour un autre. Le grant est statique, tandis que
le rôle élu varie selon l’utilisateur. Quand l’app échoue, vérifiez les deux
côtés : le grant sur le document d’app, et les lignes de permission du
rôle élu.

## Voir aussi

- [Apps](/fr/build/apps/) — enregistrer une app, modifier son grant, émettre
  et faire tourner les clés.
- [Contextes d’authentification](/fr/admin/under-the-hood/one-role-at-a-time/) — comment le
  rôle élu et le grant accompagnent chaque requête.
- [Rôles, niveaux et garde-fou d’autorité](/fr/admin/people/who-can-change-roles/) —
  le modèle de rôles d’où vient le rôle élu.
- [Gouverner l’accès](/fr/admin/) — modifier les rôles qu’une app peut élire.
- Internes sur GitHub : [app-system.md](https://github.com/wearefacet/facet/blob/master/doc/backend/app-system.md).
- [Ce que les apps peuvent atteindre](/fr/admin/apps-access/app-grants/)
