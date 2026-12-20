---
title: Composer ses rôles avec des modèles
description: Regroupez des droits réutilisables dans des modèles de rôles, composez des rôles à partir d’eux, et mettez à jour chaque rôle composé en un seul enregistrement.
type: how-to
audience: [admin, author]
features: [RBC-13]
verified_at: 35d690ca
sidebar:
  order: 4
---

Brightwater garde cinq rôles, et les cinq lisent les sociétés et les contacts
de la même façon. Quand le bloc de lecture partagé change, Ravi modifie cinq
rôles en espérant avoir tapé les mêmes lignes cinq fois. Un modèle de rôle
porte ce bloc partagé une seule fois. Chaque rôle suit le modèle, et un seul
enregistrement met à jour chaque rôle qui le suit.

Un **modèle de rôle** est un ensemble nommé de lignes de permission et
d’étiquettes de champs. Un rôle qui suit des modèles est **composé** : ses
droits sont la fusion, par le serveur, des droits de ses modèles. Un rôle
aux droits écrits à la main est **personnalisé**. Modifier un modèle
refusionne chaque rôle composé qui le suit, en une seule transaction, et les
sessions actives reçoivent le changement comme pour toute édition de rôle.

## Quand l’utiliser

- Plusieurs rôles partagent un même bloc de droits, et vous en avez assez de
  le taper rôle par rôle.
- Un droit partagé doit changer à un seul endroit, pas dans chaque rôle qui
  le porte.
- Les nouveaux rôles doivent partir d’ensembles de droits relus plutôt que
  de lignes vides.
- Un paquet du marketplace livre des ensembles de droits sous forme de
  modèles — voir [Installer des paquets](/fr/admin/apps-access/packages/).

## Avant de commencer

- **La bonne page.** Ouvrez **Configurer → Accès → Modèles de rôles**.
  Lire la page demande la permission de lecture sur `iam.RoleTemplate` ;
  sans elle, la page indique ce qui manque.
- **Le garde-fou.** Le garde-fou d’autorité des rôles s’applique — la même règle
  qui régit les écritures de rôles. Voir
  [Qui peut changer les rôles](/fr/admin/people/who-can-change-roles/).
- **Les étiquettes de champs.** Un modèle porte `visible_tags` dans la même
  carte par doctype qu’un rôle. Voir
  [Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/).

## Étapes

### 1. Créer un modèle

Sur **Configurer → Accès → Modèles de rôles**, créez un modèle. Il porte :

| Champ | Contenu |
| --- | --- |
| `name` | Le nom unique, en minuscules et tirets bas, par exemple `client_reader`. Immuable — l’id est `iam.RoleTemplate.<name>`. |
| `label` | Le nom affiché dans le sélecteur de modèles. |
| `description` | Le besoin d’accès que le modèle couvre et sa justification. |
| `permissions` | Les lignes de permission, de la même forme que celles d’un rôle. |
| `visible_tags` | La carte d’étiquettes de champs par doctype, de la même forme que celle d’un rôle. |

Ou créez-le par l’API :

```sh
curl -k -X POST -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "client_reader",
    "label": "Client reader",
    "description": "Read access to companies and contacts, shared by every sales role.",
    "permissions": [
      {"action": "read", "on": "clients.Company"},
      {"action": "read", "on": "clients.Contact"}
    ]
  }' \
  "$(facet-cli host)/Api/iam/RoleTemplate"
```

Un modèle ne porte ni `level`, ni `connectivity`, ni budget d’assistant —
ceux-là restent des pouvoirs de rôle. Un modèle n’est jamais associé à un
compte, et il ne référence aucun autre modèle.

### 2. Composer un rôle à partir de modèles

Dans l’éditeur de rôles, utilisez **+ Ajouter un modèle** et cochez les
modèles que le rôle suit. Un nouveau rôle peut partir du même sélecteur avec
**+ Construire à partir de modèles**. L’éditeur montre une bande
**Construit à partir de**, et le sélecteur affiche ce que chaque modèle
ajoute par rapport aux droits actuels.

Enregistrez le rôle avec les références — la forme API :

```sh
curl -k -X PATCH -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{"template_refs": ["client_reader"]}' \
  "$(facet-cli host)/Api/iam/Roles/iam.Roles.sales"
```

Le serveur fusionne les modèles dans les `permissions` et `visible_tags` du
rôle et stocke le résultat sur le rôle. Un rôle est composé ou personnalisé,
jamais les deux : une écriture qui pose à la fois `template_refs` et des
droits répond `422`.

### 3. Modifier un modèle et voir l’impact

Modifiez le modèle sur la même page. L’enregistrement ouvre d’abord une
fenêtre d’impact : une ligne par rôle composé, avec le nombre de membres, les
lignes et étiquettes ajoutées et retirées, et un marqueur d’élargissement
quand le changement accorde plus que ce que le rôle détient aujourd’hui.
Confirmez, et l’enregistrement refusionne chaque rôle composé en une seule
transaction.

L’essai à blanc existe aussi comme route d’API :

```sh
curl -k -X POST -H "Authorization: Bearer $(facet-cli apikey)" \
  -H "Content-Type: application/json" \
  -d '{"permissions": [{"action": "read", "on": "clients.Quote"}]}' \
  "$(facet-cli host)/Api/iam/RoleTemplate/client_reader/impact"
```

Le corps se résout comme un patch de fusion JSON sur le modèle stocké — les
clés absentes gardent le contenu stocké, `null` retire une clé — si bien que
l’aperçu rapporte exactement ce que l’enregistrement poserait. Chaque entrée
de `roles` porte :

| Clé | Contenu |
| --- | --- |
| `role` | L’id du rôle composé, par exemple `iam.Roles.sales`. |
| `members` | Les comptes qui détiennent le rôle. |
| `lines_added` / `lines_removed` | Les lignes de permission que la fusion ajouterait ou retirerait. |
| `tags_added` / `tags_removed` | Les étiquettes de champs que la fusion ajouterait ou retirerait. |
| `widens` | `true` quand le changement accorde plus que ce que le rôle détient aujourd’hui. |

Les sessions actives et les tokens d’app se rafraîchissent par le fan-out de
rôle habituel : un membre connecté voit le changement à sa requête suivante.

### 4. Rendre un rôle composé personnalisé — et revenir

Modifier les droits d’un rôle composé le rend **personnalisé** : il garde ses
droits actuels mais cesse de suivre ses modèles. L’éditeur avertit avant
l’écriture, et le document du rôle enregistre d’où viennent ses droits — les
références, la révision de chaque modèle, l’acteur, et l’heure. La page du
rôle montre cette provenance sur sa bande personnalisée.

Un rôle personnalisé peut suivre à nouveau ses modèles avec **Reconstruire
depuis les modèles** : l’éditeur demande une confirmation, et
l’enregistrement remplace aussitôt les droits du rôle par les droits fusionnés
des modèles. **Détacher** fait l’inverse — le rôle garde ses droits et cesse
de suivre, avec la même confirmation.

### 5. Supprimer un modèle

Un modèle qu’aucun rôle ne suit se supprime directement. Un modèle référencé
répond `409` avec la liste des rôles qui le suivent, et la fenêtre demande
leur sort :

| Choix | Ce que reçoit chaque rôle |
| --- | --- |
| **Les détacher** | Le rôle devient personnalisé et garde ses droits actuels. |
| **Le leur retirer** | Le rôle abandonne le modèle et refusionne ses modèles restants. Un rôle sans modèle restant devient personnalisé sans droits, et sa provenance enregistre d’où venaient ses droits. |

## Comment fonctionne la composition

La fusion est une fonction pure des modèles, dans l’ordre où `template_refs`
les liste :

| Entrée | Règle |
| --- | --- |
| `permissions` | Les lignes se concatènent, puis les lignes de mêmes `action` / `on` / `except` replient leurs périmètres en une ligne. Les périmètres repliés se combinent en OU. Une ligne sans restriction replie la ligne vers l’absence de restriction. |
| `visible_tags` | Union d’ensembles par doctype — les étiquettes que chaque modèle accorde à un chemin de doctype s’additionnent. |

L’application des droits ne lit jamais un modèle. Les droits restent
matérialisés sur le document du rôle : l’API, le journal d’audit et le
manifeste de permissions montrent toujours les droits réellement appliqués.

## Le plafond d’autorité

Le garde-fou d’autorité des rôles couvre les écritures de modèles. Une écriture
de modèle n’est permise que si vous auriez pu écrire chaque ligne à la main :
chaque ligne doit être impliquée par les lignes de votre propre rôle, et
chaque étiquette doit tenir dans les vôtres.

Une borne supplémentaire s’applique : le **plafond** — le niveau le plus
élevé parmi les rôles composés qui suivent le modèle. Un appelant sous le
plafond ne peut pas modifier le modèle, car la modification élargirait un
rôle au-dessus de lui. Le refus est le `403 Role authority refused this
write` habituel, et l’aperçu d’impact répond le même `403` que
l’enregistrement.

## Dépannage

### L’écriture répond `422 ambiguous_composition`

L’écriture a posé à la fois `template_refs` et des droits. Envoyez l’un ou
l’autre : les références pour composer, les droits pour écrire à la main.

### L’écriture répond `422 unknown_template`

Une référence nomme un modèle qui n’existe pas. Vérifiez l’orthographe — les
noms de modèles sont en minuscules et tirets bas.

### La suppression répond `409`

Des rôles suivent encore le modèle. Choisissez **Les détacher** ou **Le leur
retirer** dans la fenêtre, ou résolvez les rôles à la main et supprimez à
nouveau.

### L’écriture répond `403 Role authority refused this write`

Votre rôle n’implique pas chaque ligne que le modèle accorderait, ou le
plafond du modèle se situe au-dessus de votre niveau. Demandez à un
administrateur au niveau du plafond ou au-dessus de faire le changement.

### La page des modèles indique qu’elle ne peut pas charger

Le rôle actif n’a pas la permission de lecture sur `iam.RoleTemplate`. Les
rôles composés ne peuvent pas non plus afficher leurs droits fusionnés ni
leur bande d’origine tant que la permission n’est pas accordée.

## Voir aussi

- [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/) — le document rôle et ses champs.
- [Affecter les rôles et l’élection](/fr/admin/people/assign-roles/) — poser les rôles sur les comptes.
- [Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/) — la carte `visible_tags` qu’un modèle porte.
- [Qui peut changer les rôles](/fr/admin/people/who-can-change-roles/) — le garde-fou d’autorité en détail.
- [Installer des paquets](/fr/admin/apps-access/packages/) — les paquets livrent des modèles et composent des rôles à partir d’eux.
- Les internes sur GitHub : [rbac.md](https://github.com/wearefacet/facet/blob/master/doc/backend/rbac.md).
- [Les rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/)
