---
title: Clés des paramètres de compte
description: Chaque clé des paramètres de compte, avec son type et sa valeur par défaut.
audience: [operator, admin]
features: [PLT-17]
type: reference
sidebar:
  order: 16
verified_at: 008dd880
---

> Généré depuis `src/settings/keys.cr` par `make gen-docs-account-settings`. Ne modifiez pas ce fichier à la main.

Un administrateur personnalise l’espace de travail d’un utilisateur — langue, fuseau horaire, canaux de notification — avec des préférences propres à chaque compte. [Mes paramètres](/fr/use/account/) présente la page que voit l’utilisateur. Cette page documente le registre des clés que l’API refuse d’étendre.

Le tableau liste chaque clé enregistrée, avec son type et sa valeur par défaut. Le service stocke ces préférences sous forme de paires `(app, key)` et refuse toute paire absente de ce registre.

| Clé | Type | Valeur par défaut | Description |
|---|---|---|---|
| `core.language` | string | "en" | Code de langue de l’interface du compte. Valeurs autorisées : `en`, `fr`. |
| `core.pinned_collection_views` | array | [] | Vues de collection que le compte épingle dans les listes de doctypes. |
| `core.pinned_doctypes` | array | [] | Noms qualifiés de doctypes que le compte épingle en haut de la barre latérale. |
| `core.show_welcome` | bool | true | Si la valeur est `true`, Facet rejoue la visite de bienvenue du premier lancement ; la fermeture de la visite enregistre `false`. |
| `core.timezone` | string | "auto" | Fuseau horaire IANA utilisé pour afficher les dates et les heures du compte. |
| `notifications.email` | string | "digest" | Mode d’envoi des courriels de notification : `digest` les regroupe toutes les heures, `instant` en envoie un par notification, `off` n’en envoie aucun. |
| `notifications.in_app` | bool | true | Contrôle la diffusion des notifications côté client : cloche, badge et abonnement en direct. |

Deux clés utilisent un palier serveur avant leur valeur par défaut de registre. Si le compte ne définit pas de valeur, il utilise les réglages système de l’instance :

- `core.language` reprend la valeur de `localization.default_language`.
- `core.timezone` reprend la valeur de `localization.default_timezone`.

## Voir aussi

- [Mes paramètres](/fr/use/account/)
- [Paramètres système](/fr/admin/configure/system-settings/)