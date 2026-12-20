---
title: API Lua
description: "Les tables et fonctions que les scripts Lua peuvent appeler : `document`, `notification`, `util`, `date` et `math`."
audience: [developer]
type: reference
features: [AUT-08, DOM-08]
verified_at: f1409cdc
---

> Généré depuis `src/lua` par `make gen-docs-lua`. Ne modifiez pas ce fichier à la main.

Vous écrivez un hook de cycle de vie, une action nommée ou un champ calculé. Vous avez besoin de la surface exacte offerte par le bac à sable. Les tables ci-dessous listent chaque globale, fonction et condition d’accès selon le contexte du script. [Scripts et garde-fous](/fr/build/model/behaviour/scripts-and-guards/) explique où chaque script s’exécute et quand. Cette page est la référence exhaustive des fonctions, générée depuis le code source.

Les scripts Lua s’exécutent dans un bac à sable avec un ensemble fixe de globales. Les hooks de cycle de vie, les actions nommées et les hooks de domaine reçoivent la surface complète : `document`, `notification`, `util`, `date` et `math.clamp`. Les champs calculés reçoivent `util` et `date`, ainsi qu’une table `document` en lecture seule. Ils n’ont ni `notification` ni les accès `util` conditionnés par une requête. Les scripts reçoivent aussi l’objet `ctx` et un collecteur d’erreurs `error(msg)` ; voir les scripts de cycle de vie et les garde-fous.

## document

Les lectures acceptent un `domain.Doctype` qualifié en premier argument. Une lecture hors domaine demande un grant de domaine actif ; le contenu renvoyé se limite aux champs couverts.

| Fonction | Signature | Objectif |
| --- | --- | --- |
| `document.create` | `doc_type, content_json` | Crée un document du doctype donné dans le même domaine. |
| `document.get` | `doc_type, doc_id` | Récupère un document par doctype et ID. |
| `document.update` | `doc_type, doc_id, content_json` | Met à jour partiellement un document. |
| `document.delete` | `doc_type, doc_id` | Marque le document comme supprimé. |
| `document.list` | `doc_type, [filters], [sort], [page], [per_page]` | Liste les documents du doctype donné. |

:::note
Chaque fonction `document.*` lève une erreur Lua rattrapable en cas d’échec. Traitez-la avec `pcall`.
:::

## notification

| Fonction | Signature | Objectif |
| --- | --- | --- |
| `notification.send` | `account_id, doc_ref, kind, title, [options]` | Produit une notification pour un compte. |

## util

| Fonction | Signature | Objectif |
| --- | --- | --- |
| `util.app_host_reserved` | `s` | Renvoie `true` si le nom d’hôte est réservé par la configuration `app_hosting.domains`. |
| `util.clamp` | `x, min, max` | Limite un nombre entre min et max. |
| `util.coalesce` | `...` | Renvoie la première valeur qui n’est ni `nil` ni vide, ou `nil` si aucune valeur ne convient. |
| `util.facet_hosts` | `()` | L’ensemble des hôtes que Facet sert lui-même — que le champ `host` de `app.App` ne doit jamais déclarer. |
| `util.insecure_urls_allowed` | `()` | `allow_insecure_urls` — quand `false` (valeur par défaut), le répartiteur refuse les URL cibles qui n’utilisent pas `https`. |
| `util.is_empty` | `v` | Renvoie `true` pour `nil`, une chaîne vide, un tableau vide ou une table de hachage vide. |
| `util.json_decode` | `json_str` | Décode une chaîne JSON et renvoie une table Lua, un tableau ou une valeur. Non disponible dans les contextes transitoires. |
| `util.json_encode` | `value` | Sérialise toute valeur Lua (table, chaîne, nombre, booléen, `nil`) en chaîne JSON. Non disponible dans les contextes transitoires. |
| `util.oidc_name_tombstoned` | `s` | Renvoie `true` quand un `iam.OIDCProvider` supprimé conserve encore `name`. Contextes de cycle de vie uniquement. |
| `util.origin_owned` | `origin, host, redirect_uris, slug, no_asset` | Renvoie `true` quand l’origine est une origine valide de la forme `scheme://host[:port]` appartenant à l’app : son schéma et son hôte correspondent au `host` de l’app, à une entrée de `redirect_uris` ou au domaine d’hébergement automatique de l’app, ou quand il s’agit d’une origine loopback. |
| `util.role_has_channel` | `role_id, channel` | Renvoie `true` quand le tableau `connectivity` du rôle nommé contient le canal. Contextes de cycle de vie uniquement. |
| `util.safe_webhook_url` | `s` | Partie « hôte » de la règle de cible webhook : `true` quand l’hôte de l’URL se résout et que chaque adresse résolue est publique ou figure dans `webhook.allowed_hosts` ; un hôte qui ne se résout pas renvoie `false`. |
| `util.sha256` | `s` | Empreinte hexadécimale SHA-256. |
| `util.ulid` | `()` | Génère un ULID (26 caractères, Crockford Base32, triable par horodatage). |
| `util.valid_hostname` | `s` | Renvoie `true` pour un nom d’hôte en minuscules — sans schéma, port, chemin ni joker — de 253 caractères au maximum ; règle de forme du champ `host` de `app.App`. |
| `util.valid_https_url` | `s` | Règle de forme du champ `issuer` de `iam.OIDCProvider` : une URL https absolue avec un hôte. |
| `util.valid_issuer_url` | `s` | Règle de forme du champ `issuer` de `iam.OIDCProvider` (B-329) : une URL https absolue, ou une URL http simple sur un hôte loopback — la même exception du schéma selon l’hôte que la règle des URI de redirection (B-154). |
| `util.valid_origin` | `s` | Règle de forme d’une entrée du champ `allowed_origins` de `app.App` : une origine de la forme `scheme://host[:port]`, sans chemin, `userinfo`, `query`, `fragment` ni joker. |
| `util.valid_redirect_uri` | `s` | Règle de forme d’une entrée du champ `redirect_uris` de `app.App` — la règle `Util::RedirectUri` partagée (source de vérité unique ; `OAuth::RedirectUri` et l’endpoint d’enregistrement l’utilisent aussi) : une URL `https` absolue sur tout hôte, ou une URL `http` absolue sur un hôte loopback (`localhost`, tout sous-domaine `*.localhost`, `127.0.0.1`, `::1`) ; aucun fragment, aucun `userinfo`, aucune `query`, hôte obligatoire. |
| `util.webhook_event_names` | `()` | Le vocabulaire fermé des noms d’événements pour le champ `events` de `core.Webhook`. |

## date

| Fonction | Signature | Objectif |
| --- | --- | --- |
| `date.add` | `iso, n, unit` | Ajoute `n` unités ; un `n` négatif les soustrait. |
| `date.dateperiod_contains` | `p, x` | Renvoie `true` quand `x` se trouve dans une plage de dates calendaires, avec les deux bornes incluses. |
| `date.dateperiod_overlaps` | `a, b` | Renvoie `true` quand deux plages de dates calendaires — la forme du champ `dateperiod`, avec les deux bornes incluses — partagent un jour. |
| `date.diff` | `a, b, unit` | Distance signée de `a` à `b`. |
| `date.end_of` | `iso, unit` | Dernier jour de l’unité pour les dates ou dernière seconde entière pour les horodatages. |
| `date.now` | `()` | Renvoie l’heure UTC actuelle au format ISO 8601. |
| `date.parts` | `iso` | `{year, month, day, hour, minute, second, weekday}` en UTC ; `weekday` suit ISO-8601 (lundi = 1 … dimanche = 7) ; les champs horaires valent zéro pour une date calendaire. |
| `date.period_contains` | `p, x` | Renvoie `true` quand `x` se trouve dans une plage d’horodatages `[)` : début inclus, fin exclue. |
| `date.period_overlaps` | `a, b` | Renvoie `true` quand deux plages d’horodatages `[)` — la forme du champ `period` — partagent un instant. |
| `date.start_of` | `iso, unit` | Premier jour ou instant de l’unité `unit` qui contient la valeur : `day`, `week` (lundi, ISO-8601), `month`, `quarter`, `year`. |
| `date.today` | `()` | Renvoie la date calendaire UTC actuelle, `YYYY-MM-DD`. |

## math

| Fonction | Signature | Objectif |
| --- | --- | --- |
| `math.clamp` | `x, min, max` | Limite un nombre entre min et max. |

## Voir aussi

- [Scripts et garde-fous](/fr/build/model/behaviour/scripts-and-guards/) — où s’exécutent la création, la mise à jour, la suppression et les actions.
- [Hooks d’événement et planifiés](/fr/build/model/automation/event-hooks/) — les hooks de domaine qui partagent cette surface.
- [Commentaires et pièces jointes](/fr/build/model/relations/comments-attachments/) — doctypes de pièces jointes gérés par le système, avec leurs propres hooks.
