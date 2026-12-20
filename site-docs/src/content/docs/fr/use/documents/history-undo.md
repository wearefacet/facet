---
type: how-to
title: Historique et retour arrière
description: Consultez l’historique d’un document, revenez à une version antérieure et restaurez un document supprimé.
audience: [user]
features: [FE-06, AUD-02, AUD-04]
sidebar:
  order: 3
verified_at: eee55a2
---

Facet enregistre tous les changements apportés aux documents. La page
d’historique indique qui a modifié quoi et quand. Vous pouvez rétablir une version
antérieure ou restaurer un document supprimé.

## Avant de commencer

- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — pour
  ouvrir le document dont vous lirez l’historique.

![Page d’historique d’une réservation : la frise « Piste d’audit » à gauche et le panneau de détail du changement sélectionné à droite.](/screens/use/documents-3.png)

## Étapes

### 1. Ouvrez la page d’historique

Ouvrez le document et sélectionnez **Historique** dans l’en-tête de la page. Son
titre affiche le nom de l’enregistrement et le nombre de changements enregistrés,
par exemple *15 mutations*. Sélectionnez **Retour au document** pour revenir.

Vous pouvez aussi envoyer l’adresse de la page à un collègue : elle ouvre la même
page d’historique.

### 2. Consultez une entrée de l’historique

La frise chronologique liste tous les changements, du plus récent au plus ancien.
Chaque ligne affiche :

| Élément | Contenu |
| --- | --- |
| Action | Création, mise à jour, suppression ou instantané. |
| Document | Le document modifié. Un changement apporté à un document enfant porte sa propre pastille. |
| Résumé | Un court texte qui décrit le changement. |
| Acteur | Le compte ou le système à l’origine du changement. |
| Quand | Le temps écoulé depuis le changement. |

Sélectionnez une ligne. Le panneau de détail affiche quatre lignes :

- **Quoi** — l’action, le document et sa version à ce stade, par exemple v3.
- **Qui** — l’acteur et une pastille qui indique la cause. Exemples : *via
  Assistant*, *via Rollback*. Une modification directe affiche le canal ; une
  session de navigateur s’affiche sous le nom *facet*.
- **Quand** — la date et l’heure complètes dans votre fuseau horaire, ainsi que le
  temps relatif.
- **Réf** — l’identifiant du changement avec un bouton de copie, et le nombre de
  modifications de champs.

Sous l’en-tête, Facet liste les champs modifiés. La plupart des lignes affichent
la nouvelle valeur. Un champ retiré porte la mention *supprimé*. Une valeur que
votre rôle ne peut pas voir porte la pastille **Valeur masquée**.

### 3. Revenez à une version antérieure du document

1. Sélectionnez le changement qui contient le contenu souhaité.
2. Sélectionnez **Revenir à cette version**. La boîte de dialogue indique le
   document et le changement.
3. Sélectionnez **Restaurer**.

Facet rétablit le contenu et les détails du document dans l’état de ce changement.
Une nouvelle entrée d’instantané apparaît en haut de la frise.

:::caution[Le retour arrière écrase le contenu]
Le document reprend l’intégralité du contenu du changement sélectionné. Les
changements postérieurs disparaissent du document, mais restent dans l’historique.
Pour les retrouver, sélectionnez un changement plus récent et effectuez un nouveau
retour arrière.
:::

:::note[Jusqu’où pouvez-vous remonter ?]
Facet conserve l’historique de chaque document pendant une durée de rétention
définie. La valeur par défaut est de 180 jours. Votre administrateur définit cette
durée. Un retour vers un changement plus ancien échoue ; l’erreur indique la durée
applicable.
:::

### 4. Restaurez un document supprimé

Si vous disposez d’un lien vers la page d’historique du document supprimé,
ouvrez-le.

1. Sélectionnez l’entrée de suppression. L’indication *La restauration rétablit le
   document.* s’affiche.
2. Sélectionnez **Revenir à cette version**, puis **Restaurer**.

Facet restaure le document avec son contenu d’avant la suppression. Il restaure
aussi les documents enfants supprimés par cette opération.

:::note[La restauration reste possible à tout moment]
Facet conserve toujours l’entrée de suppression et l’état qui la précède. La durée
de rétention ne bloque pas la restauration.
:::

### 5. Annulez une action entière (administrateurs)

Un administrateur peut annuler une action qui a touché plusieurs documents : un
import, une exécution de l’assistant ou une automatisation. Dans l’espace
**Configurer**, ouvrez le journal d’audit global, sélectionnez la ligne de l’action,
puis **Restaurer l’action entière**. Chaque document retrouve son état d’avant
l’action ; les documents créés par l’action sont supprimés. L’annulation est
indivisible : si la vérification échoue pour un document, aucun changement n’est
appliqué.

Les détails et les droits requis figurent dans les pages administrateur :
[Voir qui a fait quoi](/fr/admin/history/audit/) et
[Revenir en arrière](/fr/admin/history/roll-back/).

## Exemple

Tom modifie par erreur la date d’une réservation : il décale BK-2026-0002 d’une
semaine de trop. Le client appelle. Tom ouvre **Historique** sur la réservation,
sélectionne son changement erroné, sélectionne **Revenir à cette version**, puis
confirme. La réservation retrouve son contenu d’avant l’erreur. La frise affiche
une nouvelle entrée d’instantané au nom de Tom. Aucun administrateur n’est
nécessaire.

Sélectionnez un changement : l’adresse de la page se met à jour. Envoyez l’adresse
à un collègue. Il ouvre le même changement :

```
/rentals/Booking/BK-2026-0002/history?mutation=01HRR7X9QK3V5T2W8Y4Z6A0BCD
```

## Dépannage

### Le bouton **Revenir à cette version** est absent

Le changement sélectionné est le plus récent. Un retour arrière ne modifierait
rien. Sélectionnez un changement plus ancien.

Votre rôle ne dispose peut-être pas de la permission de mise à jour sur le type
d’enregistrement. Facet affiche la raison sous le bouton.

### Facet refuse le retour arrière

Le changement sélectionné est antérieur à la durée de rétention. L’erreur indique
cette durée. Demandez à votre administrateur de l’allonger, ou travaillez avec le
contenu actuel.

### Une entrée affiche **Valeur masquée**

Votre rôle ne peut pas voir ce champ. Le journal liste quand même le changement,
mais pas la valeur. Voir
[Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

### Un lien partagé n’ouvre pas le changement

La page charge automatiquement les pages plus anciennes. Si elle ne trouve pas le
changement, elle l’indique. Le changement est peut-être antérieur à la durée de
rétention, ou le lien est incorrect.

## Voir aussi

- [Consulter et modifier un document](/fr/use/documents/view-and-edit/) — la page
  depuis laquelle vous ouvrez un document.
- [Le journal des mutations](/fr/admin/under-the-hood/change-log/) — ce que Facet
  enregistre pour chaque changement, pour approfondir d’un niveau.
- [Voir qui a fait quoi](/fr/admin/history/audit/) — la vue administrateur de tous
  les changements.
- [Revenir en arrière](/fr/admin/history/roll-back/) — le retour arrière en détail,
  avec ses limites.
- [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/)
