---
title: Clés des paramètres système
description: Toutes les clés des paramètres système, avec leur type et leur valeur par défaut.
audience: [operator, admin]
features: [PLT-02]
type: reference
sidebar:
  order: 14
verified_at: 008dd880
---

> Généré depuis `src/system_settings/spec.cr` et `data/seeds/core.SystemSettings/definition.yml` par `make gen-docs-system-settings`. Ne modifiez pas ce fichier à la main.

Un administrateur épingle un paramètre de la plateforme — fenêtres de rétention, fuseau horaire, modèle de l’assistant — sans redéploiement. Le tableau liste chaque clé `core.SystemSettings`, son type et la valeur par défaut intégrée fournie par le fichier de configuration. [Paramètres système](/fr/admin/configure/system-settings/) explique comment épingler et désépingler ; cette page est le registre exhaustif des clés. Certaines clés imposent des limites strictes ; voir [Limites](/fr/reference/limits/).

Les paramètres système forment la configuration d’exécution de la plateforme. Un seul document, `core.SystemSettings` (id `settings`), contient toutes les clés.

- **Un champ non nul épingle la valeur.**
- **Un `null` explicite rétablit la valeur du fichier de configuration.**

Le registre liste chaque clé, son type et la valeur par défaut intégrée que fournit le palier fichier.

Les valeurs par défaut sont calculées, non stockées. Le générateur construit la configuration intégrée à partir d’un YAML minimal en mémoire, puis exécute le repli vers le fichier de chaque entrée — le troisième palier du code. À l’exécution, une valeur épinglée dans le document est prioritaire sur la valeur par défaut.

Les clés secrètes n’apparaissent jamais dans une réponse de l’API de lecture. Un opérateur les définit avec le flux de préparation puis d’adoption ; la valeur réside dans le magasin de secrets. Son effacement rétablit la valeur du fichier de configuration.

| Clé | Type | Valeur par défaut | Description |
|---|---|---|---|
| `artifact.grant_prune_days` | number | 7 | Nombre de jours qu’une ligne de grant éphémère reste conservée après son expiration avant que la purge ne la supprime ; la fenêtre compte depuis l’expiration du lien, et non depuis son émission. |
| `artifact.grant_ttl_media_seconds` | number | 21600 | Nombre de secondes pendant lesquelles un lien signé reste valide pour l’audio et la vidéo, afin qu’un saut dans la lecture ne rencontre pas d’URL expirée. |
| `artifact.grant_ttl_seconds` | number | 3600 | Nombre de secondes pendant lesquelles un lien de téléchargement signé reste valide pour les documents et les images. |
| `artifact.prune_after_days` | number | 30 | Nombre de jours pendant lesquels un artefact reste protégé après la fin de sa dernière référence, avant que la purge ne puisse le supprimer. |
| `artifact.storage.type` | string | "filesystem" | Affiche l’adaptateur de stockage effectif ; l’adaptateur est initialisé au démarrage à partir du fichier de configuration et le garde-fou d’écriture refuse un épinglage. |
| `assistant.api_endpoint` | string | "https://api.openai.com/v1" | URL de l’endpoint compatible OpenAI. |
| `assistant.api_key` | secret | — | Définie avec le flux de préparation puis d’adoption ; l’état affiché est `set/not-set`, jamais la valeur. |
| `assistant.auto_execute_tools` | bool | true | Si la valeur est `true`, les outils enregistrés s’exécutent sans échange de confirmation. |
| `assistant.max_history` | number | — | Nombre de tours de conversation conservés dans le contexte. |
| `assistant.max_tokens` | number | — | Limite de tokens de complétion. |
| `assistant.model` | string | "gpt-4o" | Identifiant du modèle (par exemple `gpt-4o`). |
| `assistant.name` | string | "Assistant" | Nom affiché dans chaque interface de l’assistant — fenêtre de l’espace de travail, fenêtre du builder et point d’entrée de la barre supérieure. |
| `assistant.system_prompt` | text | — | Prompt définissant la personnalité par défaut. |
| `assistant.temperature` | number | — | Température d’échantillonnage, de 0.0 à 2.0. |
| `iam.auth.mode` | string | "hybrid" | `hybrid` autorise la connexion par mot de passe et la connexion fédérée ; `oidc_only` supprime la connexion par mot de passe. |
| `iam.change_password_expiration` | number | 86400 | Durée de validité, en secondes, des liens et tokens d’identification : le lien de réinitialisation du mot de passe, le lien d’invitation et le token de définition du premier mot de passe partagent la même fenêtre. |
| `iam.mfa.enforcement` | string | "preferred" | `preferred` demande l’enrôlement sans jamais bloquer ; `always` bloque toute connexion d’un compte non enrôlé à l’étape d’enrôlement. |
| `iam.mfa.type` | string | "totp" | `totp` active la MFA TOTP ; `none` la désactive — aucune demande de vérification, aucun blocage à l’étape d’enrôlement. |
| `iam.oidc.provision_roles` | stringlist | [] | Rôles attribués à chaque compte provisionné en JIT dont le fournisseur ne définit pas `default_role` — par exemple un rôle `employee`. |
| `iam.service_accounts.email_domain` | string | "service-acct.facet" | Domaine ajouté à chaque adresse de compte de service : `<id>@<domaine>` pour un compte autonome et `app-<slug>@<domaine>` pour un compte détenu par une application. Nom d’hôte en minuscules avec au moins un point ; la valeur par défaut est `service-acct.facet`. |
| `localization.default_language` | string | "en" | Code de langue appliqué aux comptes qui n’ont pas leur propre langue. |
| `localization.default_timezone` | string | "auto" | Nom de fuseau horaire IANA (par exemple `Europe/Paris`) appliqué aux comptes sans fuseau horaire défini, ou `auto` pour utiliser le fuseau horaire du navigateur — la valeur par défaut intégrée. |
| `mail.adapter` | string | "dev" | `dev` écrit les courriels dans `stdout` ; `smtp` les distribue via le sous-objet `smtp`. |
| `mail.from_address` | string | "no-reply@facet.local" | Adresse d’expéditeur de l’enveloppe et des en-têtes. |
| `mail.from_name` | string | "Facet" | Nom affiché dans l’en-tête From. |
| `mail.smtp.host` | string | "localhost" | Nom d’hôte du serveur SMTP. |
| `mail.smtp.password` | secret | — | Définie avec le flux de préparation puis d’adoption ; l’état affiché est `set/not-set`, jamais la valeur. |
| `mail.smtp.port` | number | 587 | Port du serveur SMTP (1-65535). |
| `mail.smtp.use_tls` | bool | true | Fait passer la connexion à STARTTLS après son établissement. |
| `mail.smtp.username` | string | — | Identifiant d’authentification SMTP. |
| `mutations.retention_days` | number | 180 | Nombre de jours d’historique de modifications conservés par document ; les entrées plus anciennes sont compactées en un instantané et toute demande de retour arrière au-delà de la fenêtre reçoit une réponse `404`. |
| `tombstone.content_retention_days` | number | 30 | Nombre de jours pendant lesquels un document supprimé conserve son contenu avant que la purge ne l’efface. |

## Voir aussi

- [Paramètres système](/fr/admin/configure/system-settings/)