---
type: how-to
title: Notifications et mentions
description: Prévenez des personnes depuis vos scripts et mentionnez-les dans les commentaires.
audience: [author, user]
features: [AUT-06]
sidebar:
  order: 2
verified_at: f1881aa
---

Un ticket de maintenance reste sans responsable pendant deux jours, car personne n’était au courant. Une notification est un message court dans le menu de la cloche d’une personne ; il pointe vers un document. Deux chemins en créent : vous tapez `@` dans un commentaire, ou un script en envoie. Cette page couvre les deux chemins, avec l’interrupteur qui les rend silencieux. Le chemin script demande un appel Lua ; le chemin mention n’exige aucun code.

## Quand l’utiliser

- Une étape de revue doit prévenir son réviseur sans boucle de courriel.
- Un collègue doit savoir qu’une mention le vise dans un commentaire.
- Vous lisez les notifications mais voulez que le badge et le panneau restent silencieux.

## Avant de commencer

- **Pour les @mentions :** vous saisissez du texte dans un champ `longtext` sur n’importe quel document — un commentaire en est un ; voyez [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/).
- **Pour les notifications par script :** vous écrivez du Lua dans un script de doctype ou un hook.

## Mentionner une personne

Tapez `@` dans n’importe quel champ `longtext` — un commentaire, les notes d’un ticket ou un corps de texte libre — et choisissez un nom dans la liste. Le sélecteur insère un lien markdown vers le compte. Les écritures API et les scripts peuvent aussi stocker l’URN du compte sans lien. Chaque doctype doté d’un champ `longtext` se comporte de la même façon, via l’interface, l’API REST, un agent ou un script. Trois règles limitent les notifications :

- Se mentionner soi-même n’envoie rien.
- Le lien markdown vers le compte et la forme URN sans lien déclenchent tous deux une notification ; un simple `@nom` sans URN ne le fait pas.
- Une modification ne notifie que les personnes nouvellement mentionnées. Une mention déjà présente reste silencieuse.

Pour Tom, les formes acceptées sont
`[@Tom Aaland](urn:facet:iam.Account.tom@brightwater.example)` et
`urn:facet:iam.Account.tom@brightwater.example`. L’éditeur affiche la forme URN sans lien comme texte brut ; la forme lien produit une pastille.

Une mention ne divulgue jamais ce que la personne ne peut pas ouvrir : un destinataire sans accès en lecture au document ne reçoit aucune notification.

Chaque notification indique son origine : une app ou Facet lui-même. Le lecteur distingue ainsi une notification créée par une app de celle d’une personne.

## Activer ou désactiver le panneau

1. Ouvrez **Paramètres** et sélectionnez la section **Notifications**.
2. Activez ou désactivez **Notifications dans l’application**.

Lorsque l’option est désactivée, la cloche, le badge et le panneau en direct cessent de signaler les notifications. Rien n’est perdu : Facet enregistre toujours les notifications, et la réactivation montre ce qui est arrivé pendant cette désactivation.

## Envoyer depuis un script

Les scripts envoient des notifications avec `notification.send`. La fonction prend un destinataire, un document cible et le message. Un appel complet dans un hook create d’un ticket de maintenance Brightwater :

```lua
local export = {}

function export.create(ctx)
  if ctx.actor == nil then return end
  if not ctx.root.assignee then return end
  local ok, sent = pcall(
    notification.send,
    ctx.root.assignee,
    nil,
    "ticket_assigned",
    "A ticket was assigned to you",
    {
      icon = "wrench",
      body = "Reported by " .. tostring(ctx.actor_id)
    }
  )
  if not ok then
    ctx.error("Failed to notify: " .. tostring(sent))
  end
end

return export
```

| Argument | Signification |
| --- | --- |
| Destinataire | Un identifiant de compte. Utilisez un champ du document, comme ci-dessus. |
| Document | L’identifiant qualifié du document à ouvrir. `nil` désigne le document courant. |
| Type | Une étiquette courte, par exemple `ticket_assigned`. |
| Titre | Le texte d’une ligne dans le menu de la cloche. |
| Options | Une icône, un corps plus long, des données structurées et des boutons. |

Un bouton est un descripteur d’action — `{ key = "confirm", label = "Confirm", variant = "primary" }` — et il doit nommer une action qui existe sur le document cible. Trois règles bornent l’envoi :

- **L’envoi attend l’écriture.** Facet enregistre la notification seulement après l’enregistrement du changement qui l’a provoquée. Un changement qui échoue n’envoie rien.
- **Les boutons s’exécutent avec les droits du lecteur.** Un bouton nomme une action sur le document cible ; son exécution passe par la même vérification que le menu du document. Une notification ne peut jamais conférer un droit que le lecteur n’a pas.
- **Un bouton ne peut être utilisé qu’une fois.** La première action réussie désactive tous les boutons de cette notification ; une seconde utilisation provoque une réponse `409`.

Enveloppez l’appel dans `pcall` quand un échec est acceptable ; un envoi mal formé lève une erreur Lua au moment de l’envoi.

## Exemple

Le flux de mention par commentaire, de bout en bout, sur l’exemple Brightwater. Lucía commente le ticket de maintenance `MT-2026-0004` :

```markdown
[@Tom Aaland](urn:facet:iam.Account.tom@brightwater.example) can you order the contact cleaner today?
```

Facet crée une notification pour Tom, qui pointe vers le ticket. Le titre affiche *Lucía Ferrer mentioned you* — le ticket n’a pas de champ `name`, `title` ou `label`, donc le libellé hôte est abandonné plutôt que deviné. Sur un doctype qui en a un, le titre le porte : *Lucía Ferrer mentioned you on Main tent 10x15*. Tom ouvre la cloche, sélectionne l’entrée et accède au ticket. L’entrée reste non lue tant qu’il ne la lit pas ou ne l’écarte pas.

## Dépannage

**Une mention n’a produit aucune notification.**

Vous vous êtes mentionné vous-même, vous avez écrit un simple `@nom` ou une URN de compte invalide, ou la personne ne peut pas lire le document. Le lien markdown vers le compte et la forme URN sans lien peuvent tous deux envoyer une notification ; un simple `@nom` ne le peut pas. Une personne qui ne peut pas lire le document ne reçoit rien.

**La cloche ne montre rien de nouveau.**

La préférence est peut-être désactivée, ou la notification a déjà été lue. Vérifiez **Paramètres → Notifications**.

**Mon envoi par script échoue avec une erreur de validation.**

Un argument requis manque ou est trop long : le titre accepte au plus 256 caractères, et les boutons doivent nommer des actions qui existent sur le document cible.

**Les boutons d’une notification ne font rien pour moi.**

L’action exige un droit que votre rôle ne porte pas, ou la notification a déjà déclenché son unique action. Pour le premier cas, demandez à un administrateur ; attendez-vous à `409` pour le second.

## Voir aussi

- [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/) — pour en savoir plus sur les mentions.
- [Hooks d’événement et planifiés](/fr/build/model/automation/event-hooks/) — envoyer des notifications à chaque changement, pas seulement dans les commentaires.
- [Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/) — comment les notifications arrivent à la cloche.
- Une app liste ses propres notifications avec `?app=<id>` sur la route des notifications — voyez [Ce qu’une app peut faire](/fr/build/apps/connect/what-an-app-can-do/).
- Documentation interne sur GitHub : [notifications.md](https://github.com/wearefacet/facet/blob/master/doc/backend/notifications.md).
