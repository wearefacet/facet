---
title: Clés du fichier de configuration
description: Chaque clé du fichier de configuration, avec sa section, son type et sa valeur par défaut.
audience: [operator]
features: [PLT-01]
type: reference
sidebar:
  order: 15
verified_at: 4c53b76d
---

> Généré depuis `src/config.cr` et les chargeurs de section qu’il appelle par `make gen-docs-config-keys`. Ne modifiez pas ce fichier à la main.

Vous modifiez `config.{env}.yml` ; cette page donne la clé exacte, son type et sa valeur par défaut. Le tableau groupe par section toutes les clés lues par les chargeurs. [Fichiers de configuration](/fr/admin/configure/configuration-files/) explique les sections et le chargement du fichier. Certaines limites définies par ces clés sont documentées dans [Limites](/fr/reference/limits/), avec leurs points d’application.

Le fichier de configuration YAML (`config.{env}.yml`) fait autorité pour la configuration d’exécution. `APP_ENV` choisit le fichier ; `FACET_CONFIG_FILE` indique un chemin explicite. Une balise `!env NAME` insère la valeur d’une variable d’environnement partout dans le fichier.

Les chargeurs lisent les clés ci-dessous :
- Une clé absente conserve sa valeur par défaut intégrée.
- Une clé obligatoire absente fait échouer le démarrage.

| Section | Clé | Type | Valeur par défaut | Description |
|---|---|---|---|---|
| (root) | `app_hosting` | map | — | Adresses automatiques des apps : un mappage facultatif dont la liste `domains` contient des modèles d’origine avec un joker (un `*` dans un composant du nom d’hôte) ; le slug de l’app remplit ce modèle et une entrée peut contenir une liste `exceptions`. Voir la documentation du système d’apps. |
| (root) | `artifact_base_url` | string | required | Origine qui sert les octets des artefacts. |
| (root) | `artifact_grant_secret` | string | required | Clé de signature des grants de téléversement et de téléchargement d’artefacts ; peut venir de la variable d’environnement `ARTIFACT_GRANT_SECRET`. |
| (root) | `artifact_grant_secret_previous` | string | — | Secret de grant précédent, toujours accepté pendant la rotation ; peut venir de la variable d’environnement `ARTIFACT_GRANT_SECRET_PREVIOUS`. |
| (root) | `base_url` | string | defaults to host | URL de base publique utilisée pour construire les liens absolus. |
| (root) | `host` | string | "localhost:3000" | Hôte et port sur lesquels le serveur écoute ; la valeur peut contenir un schéma lorsqu’un proxy inverse assure la terminaison TLS. |
| (root) | `snapshot_every` | integer | 10 | Nombre de mutations entre deux instantanés automatiques de projection. |
| (root) | `trusted_proxies` | string list | [] | Adresses de proxy inverse dont le serveur considère les chaînes `X-Forwarded-For` comme fiables. |
| app_hosting | `domains` | list | [] | Liste de modèles d’origine avec un joker. Chaque entrée est une chaîne URL ou un mappage avec `url` et une liste facultative `exceptions`. |
| app_hosting.domains | `<entry>.exceptions` | string list | [] | Noms d’hôte nus en minuscules exclus des adresses générées pour une entrée de type mappage ; chaque nom doit correspondre au modèle d’URL. |
| app_hosting.domains | `<entry>.url` | string | required for mapping entries | URL d’origine avec joker pour une entrée de type mappage ; le slug de l’app remplace le `*` unique dans un composant du nom d’hôte. |
| artifact | `grant_prune_cron` | string | "0 5 * * *" | Planification de la tâche de purge des grants expirés. |
| artifact | `grant_prune_days` | integer | 7 | Nombre de jours pendant lesquels une ligne de grant éphémère expirée est conservée avant sa suppression par la purge ; `0` conserve toutes les lignes expirées pour toujours. |
| artifact | `grant_ttl_media_seconds` | integer | 21600 | TTL d’un lien de téléchargement signé pour l’audio et la vidéo, en secondes. |
| artifact | `grant_ttl_seconds` | integer | 3600 | TTL d’un lien de téléchargement signé pour les documents et les images, en secondes. |
| artifact | `max_upload_bytes` | integer | 52428800 | Limite stricte de la taille d’un corps de téléversement, en octets. |
| artifact | `prune_after_days` | integer | 30 | Nombre de jours pendant lesquels un artefact non référencé reste éligible avant sa suppression par la purge. |
| artifact | `upload_grant_ttl_seconds` | integer | 300 | TTL d’une URL de téléversement signée, en secondes. |
| artifact.storage | `access_key_id` | string | — | Clé d’accès S3 ; peut venir de la variable d’environnement `S3_ACCESS_KEY_ID`. |
| artifact.storage | `bucket` | string | — | Bucket S3 ; obligatoire pour `s3`. |
| artifact.storage | `directory` | string | "tmp/uploads/dev" | Répertoire du stockage `filesystem`. |
| artifact.storage | `endpoint` | string | — | Endpoint compatible S3 ; peut venir de la variable d’environnement `S3_ENDPOINT`. |
| artifact.storage | `public` | boolean | false | Si la valeur est `true`, le service sert les octets des artefacts depuis une origine publique. |
| artifact.storage | `region` | string | — | Région S3 ; obligatoire pour `s3`. |
| artifact.storage | `secret_access_key` | string | — | Clé secrète S3 ; peut venir de la variable d’environnement `S3_SECRET_ACCESS_KEY`. |
| artifact.storage | `type` | string | "filesystem" | Backend de stockage d’objets : `filesystem` ou `s3` ; l’entrée de stockage elle-même est obligatoire. |
| assistant | `api_endpoint` | string | "https://api.openai.com/v1" | Endpoint d’API compatible OpenAI. |
| assistant | `api_key` | string | — | Clé API du fournisseur de l’assistant. |
| assistant | `auto_execute_tools` | boolean | true | Exécute les outils enregistrés sans échange de confirmation. |
| assistant | `cancel_ttl_seconds` | integer | 15 | TTL de la clé Redis d’annulation d’un tour en streaming. |
| assistant | `include_usage` | boolean | true | Demande au fournisseur le nombre de tokens pour les tours en streaming ; à désactiver pour un fournisseur qui refuse ce champ. |
| assistant | `max_history` | integer | — | Tours de conversation conservés dans l’historique ; une valeur vide signifie un historique illimité. |
| assistant | `max_retries` | integer | 2 | Tentatives du fournisseur réessayées après une erreur transitoire ; `0` désactive les nouvelles tentatives. |
| assistant | `max_tokens` | integer | — | Limite de tokens de complétion ; une valeur vide signifie l’absence de limite. |
| assistant | `model` | string | "gpt-4o" | Identifiant du modèle. |
| assistant | `name` | string | "Assistant" | Nom affiché dans chaque interface de l’assistant. |
| assistant | `retry_base_delay_ms` | integer | 1000 | Délai initial de l’attente exponentielle entre deux tentatives, en millisecondes. |
| assistant | `retry_max_delay_ms` | integer | 30000 | Délai maximal de l’attente exponentielle entre deux tentatives, en millisecondes. |
| assistant | `system_prompt` | string | — | Prompt définissant la personnalité par défaut. |
| assistant | `temperature` | number | — | Température d’échantillonnage, de 0.0 à 2.0. |
| assistant | `turn_sweep_cron` | string | "*/5 * * * *" | Planification du balayage des tours obsolètes. |
| assistant | `turn_timeout_seconds` | integer | 900 | Nombre de secondes pendant lesquelles un tour d’agent en cours peut rester sans changement d’état avant que le balayage ne le marque comme échoué. |
| assistant | `usage_prune_cron` | string | "30 4 * * *" | Planification de la purge du registre d’utilisation de l’assistant. |
| assistant | `usage_retention_days` | integer | 0 | Nombre de jours de conservation du registre d’utilisation de l’assistant ; `0` le conserve pour toujours. |
| cache | `definition_hit_capacity` | integer | 1024 | Capacité du cache des définitions de doctype pour les recherches abouties. |
| cache | `definition_miss_capacity` | integer | 256 | Capacité du cache des définitions de doctype pour les recherches infructueuses. |
| cache | `expiry_sweep_cron` | string | "* * * * *" | Planification de la tâche d’expiration des caches de processus. |
| cache | `oidc_discovery_capacity` | integer | 128 | Capacité de chaque cache de découverte OIDC. |
| cache | `oidc_discovery_ttl_s` | integer | 300 | Durée de validité d’une entrée du cache de découverte OIDC, en secondes. |
| cache | `role_hit_capacity` | integer | 256 | Capacité du cache des rôles pour les recherches abouties. |
| cache | `role_miss_capacity` | integer | 64 | Capacité du cache des rôles pour les recherches infructueuses. |
| cache | `staleness_ttl_s` | integer | 300 | Nombre de secondes pendant lesquelles le cache d’un processus peut servir des données après une diffusion d’invalidation perdue ; `0` désactive la limite. |
| cache | `template_compile_capacity` | integer | 512 | Capacité du cache des modèles compilés. |
| cache | `template_compile_source_bytes` | integer | 1048576 | Budget total maximal en octets du code source conservé dans le cache des modèles compilés. |
| database | `replica_max_wait_ms` | integer | 100 | Nombre de millisecondes qu’une lecture attend avant de consulter le primaire, le temps que la réplique atteigne la position de rejeu minimale requise ; cette valeur doit être positive. |
| database | `replica_poll_interval_ms` | integer | 5 | Intervalle entre deux interrogations de la position de rejeu de la réplique, en millisecondes ; cette valeur doit être positive. |
| database | `replica_recover_after` | integer | 3 | Nombre d’interrogations réussies consécutives, chacune avec un retard inférieur ou égal au plafond de reprise, qui ramènent les lectures sur la réplique ; cette valeur doit être positive. |
| database | `replica_recover_lag_bytes` | integer | 10240000 | Plafond de retard de reprise en octets de WAL : une interrogation à ce plafond ou en dessous compte pour le rétablissement ; cette valeur doit être positive. |
| database | `replica_recover_lag_ms` | integer | — | Alias obsolète de `replica_recover_lag_bytes`, converti à 1024 octets par milliseconde. Définissez l’un des deux. |
| database | `replica_stale_after_ms` | integer | 2000 | Nombre de millisecondes sans interrogation réussie après lesquelles la réplique est déclarée défaillante — chaque lecture va au primaire jusqu’à une interrogation réussie ; cette valeur doit être positive. |
| database | `replica_trip_after` | integer | 2 | Nombre d’interrogations échouées consécutives qui ouvrent le coupe-circuit et retirent les lectures de la réplique ; cette valeur doit être positive. |
| database | `replica_trip_lag_bytes` | integer | 30720000 | Plafond de retard de déclenchement en octets de WAL (primaire moins position de rejeu de la réplique) : un retard supérieur pendant `replica_trip_lag_sustained_ms` ouvre le coupe-circuit ; cette valeur doit être positive. |
| database | `replica_trip_lag_ms` | integer | — | Alias obsolète de `replica_trip_lag_bytes`, converti à 1024 octets par milliseconde. Définissez l’un des deux. |
| database | `replica_trip_lag_sustained_ms` | integer | 1000 | Durée pendant laquelle le retard doit rester au-dessus de `replica_trip_lag_bytes` avant l’ouverture du coupe-circuit, en millisecondes ; cette valeur doit être positive. |
| database | `replica_trip_poll_interval_ms` | integer | 10000 | Intervalle entre deux interrogations de la réplique quand le coupe-circuit est ouvert, en millisecondes ; cette valeur doit être positive. |
| database | `statement_timeout_ms` | integer | — | PostgreSQL `statement_timeout` sur chaque connexion mutualisée du processus serveur ; en son absence, la valeur par défaut PG s’applique. |
| database.cluster.databases | `<name>.checkout_timeout_s` | number | — | Durée d’attente d’une réservation de connexion libre, en secondes ; en son absence, la valeur par défaut du pilote s’applique. |
| database.cluster.databases | `<name>.initial_pool_size` | integer | — | Taille initiale du pool ; en son absence, la valeur par défaut du pilote s’applique. |
| database.cluster.databases | `<name>.max_pool_size` | integer | — | Taille maximale du pool ; en son absence, la valeur par défaut du pilote s’applique. |
| database.cluster.databases | `<name>.replica.checkout_timeout_s` | number | — | Durée d’attente d’une réservation de connexion à la réplique, en secondes. |
| database.cluster.databases | `<name>.replica.initial_pool_size` | integer | — | Taille initiale du pool de réplique. |
| database.cluster.databases | `<name>.replica.max_pool_size` | integer | — | Taille maximale du pool de réplique. |
| database.cluster.databases | `<name>.replica.url` | string | required when replica is set | URL de réplique en lecture seule pour l’entrée. |
| database.cluster.databases | `<name>.resources` | string list | required | Ressources servies par l’entrée : identifiants de domaine, tags de sous-système préfixés par `$`, ou `*`. |
| database.cluster.databases | `<name>.url` | string | required | URL de connexion d’une base de données physique. |
| dev.domain_watch | `documents` | string | "preserve" | Mode de rétention entre les cycles de synchronisation : `preserve` conserve les documents créés par l’app ; `discard` recrée les données initiales à partir du bundle. |
| dev.domain_watch | `path` | string | required when domain_watch is set | Racine de surveillance : un répertoire parent dont les enfants sont des bundles gérés. |
| dev.domain_watch | `poll_ms` | integer | 500 | Intervalle d’interrogation, en millisecondes ; minimum 100. |
| domains | `excluded` | string list | [] | Si cette clé est définie, le service sert tous les domaines sauf ceux de cette liste. Elle est mutuellement exclusive avec `included`. |
| domains | `included` | string list | [] | Si cette clé est définie, le service ne sert que ces domaines. |
| event | `generic_streams` | map list | [] | Politiques de rétention des streams génériques ; chaque entrée nomme un canal et sa fenêtre de rétention. |
| event | `group_reconcile_cron` | string | "0 * * * *" | Planification du retrait des groupes de consommateurs obsolètes. |
| event | `group_reconcile_idle_s` | integer | 3600 | Seuil d’inactivité d’un consommateur avant la destruction d’un groupe obsolète, en secondes. |
| event | `lag_check_cron` | string | "*/10 * * * *" | Planification du contrôle du retard des consommateurs. |
| event | `lag_warn_entries` | integer | 100000 | Retard d’un groupe de consommateurs à partir duquel un avertissement de perte lié au trim est journalisé. |
| event | `maxlen` | integer | 1000000 | Limite approximative de longueur d’un stream ; les entrées plus anciennes sont supprimées par le trim. |
| event | `partitions` | integer | 16 | Partitions de stream (shards) par stream. |
| event | `retention_seconds` | integer | 600 | Fenêtre d’éviction temporelle des entrées de stream, en secondes. `0` désactive le trim. |
| event | `trim_cron` | string | "* * * * *" | Planification du trim temporel des streams. |
| event | `url` | string | required | URL de connexion Redis pour le bus d’événements ; la section elle-même est obligatoire. |
| event.generic_streams | `channel` | string | required | Nom du canal Redis d’un stream générique ; il doit être non vide et unique dans la liste. |
| event.generic_streams | `retention_seconds` | integer | required | Fenêtre d’éviction temporelle de ce stream générique, en secondes ; elle doit être supérieure à `0`. |
| event.stream | `block_time_delta` | number | 0.7 | Facteur d’adaptation du temps de blocage. |
| event.stream | `max_block_time` | number | 2.0 | Blocage `XREADGROUP` le plus long, en secondes. |
| event.stream | `max_messages_count` | integer | 10 | Nombre de messages lus par appel `XREADGROUP`. |
| event.stream | `min_block_time` | number | 0.1 | Blocage `XREADGROUP` le plus court, en secondes. |
| hooks | `lease_ttl_s` | integer | 600 | Durée de validité du lease du planificateur de hooks, en secondes. |
| hooks | `scheduler_poll_interval_s` | number | 5.0 | Intervalle entre deux interrogations du planificateur de hooks, en secondes. |
| iam | `change_password_expiration` | integer | 86400 | Durée de validité des liens d’identification (réinitialisation, invitation, définition du premier mot de passe), en secondes. |
| iam | `invite_cooldown_seconds` | integer | 300 | Délai minimal entre deux courriels d’invitation pour un même compte, en secondes ; `0` désactive le garde-fou. |
| iam | `password_reset_cooldown_seconds` | integer | 300 | Délai minimal entre deux demandes de réinitialisation du mot de passe pour un même compte ou une même IP cliente, en secondes ; `0` désactive le garde-fou. |
| iam | `redis_index_reconcile_cron` | string | "0 * * * *" | Planification de la tâche de réconciliation des index Redis IAM. |
| iam | `secure_cookies` | boolean | true | Définit le flag `Secure` sur les cookies d’authentification ; à désactiver uniquement en développement HTTP simple. |
| iam.auth | `mode` | string | "hybrid" | Modes de connexion : `hybrid` conserve la connexion par mot de passe ; `oidc_only` la supprime. |
| iam.jwt | `access_token_ttl` | integer | 900 | Durée de validité d’un token d’accès, en secondes. |
| iam.jwt | `dpop_iat_future_tolerance` | integer | 10 | Décalage `iat` dans le futur accepté pour une preuve DPoP, en secondes. |
| iam.jwt | `dpop_iat_past_tolerance` | integer | 30 | Décalage `iat` dans le passé accepté pour une preuve DPoP, en secondes. |
| iam.jwt | `preview_token_ttl` | integer | 3600 | Durée de validité du token d’une session de prévisualisation, en secondes ; une session de prévisualisation renouvelle le token avant son expiration. |
| iam.jwt | `refresh_grace_window` | integer | 10 | Nombre de secondes pendant lesquelles un refresh token reste accepté après sa rotation. |
| iam.jwt | `refresh_token_ttl` | integer | 1209600 | Durée de validité d’un refresh token, en secondes. |
| iam.mfa | `enforcement` | string | "preferred" | Application de la MFA : `preferred` demande l’enrôlement sans bloquer ; `always` bloque les connexions des comptes non enrôlés. |
| iam.mfa.totp | `enabled` | boolean | true | Propose une connexion multi-facteur avec TOTP. |
| iam.mfa.totp | `issuer` | string | "Facet" | Nom de l’émetteur dans l’URI `otpauth`. |
| iam.mfa.totp | `window` | integer | 1 | Nombre de pas de temps TOTP acceptés autour du pas actuel. |
| iam.oidc | `provision_roles` | string[] | [] | Rôles reçus par chaque compte provisionné OIDC quand son fournisseur ne définit pas `default_role` ; les entrées sont des références `iam.Roles`. |
| iam.service_accounts | `email_domain` | string | "service-acct.facet" | Domaine ajouté aux adresses de comptes de service : `<id>@<domain>` pour un compte autonome, `app-<slug>@<domain>` pour un compte détenu par une application ; nom d’hôte en minuscules avec au moins un point. |
| import_export | `export_batch_bytes` | integer | 8388608 | Budget en octets d’un lot d’export de documents. |
| import_export | `export_batch_rows` | integer | 500 | Nombre maximal de lignes dans un lot d’export de documents. |
| import_export | `export_max_row_bytes` | integer | 8388608 | Taille maximale en octets d’une ligne de document exportée. |
| import_export | `max_import_rows` | integer | 100000 | Limite de lignes d’un fichier d’import ; la tâche refuse un fichier plus grand en nommant la limite, avant toute écriture de ligne. |
| import_export | `wait_poll_ms` | integer | 500 | Intervalle d’interrogation d’une requête d’import ou d’export `wait=true`, en millisecondes. |
| import_export | `wait_timeout_s` | integer | 30 | Nombre de secondes pendant lesquelles une requête `wait=true` attend avant de renvoyer la réponse de mise en file d’attente. |
| jobs | `auto_backfill_on_grant` | boolean | true | Met en file une tâche `replication_backfill` par doctype consommateur quand un grant de domaine s’active ; `false` désactive cette mise en file. |
| jobs | `batch` | integer | 32 | Lignes prises en charge à chaque passe. |
| jobs | `enabled` | boolean | true | Démarre le worker de tâches de fond. |
| jobs | `lease_ttl_s` | integer | 60 | Nombre de secondes pendant lesquelles une tâche prise en charge reste en cours avant que le balayage des leases ne la remette en file. |
| jobs | `long_lease_ttl_s` | integer | 3600 | Horizon de lease pour les types de tâches longs comme `import` et `export`, en secondes. |
| jobs | `max_concurrent` | integer | 4 | Nombre maximal de fibres de tâches exécutées simultanément ; une passe de prise en charge est bloquée lorsque ce nombre de tâches est atteint, donc un type lourd (un import) ne multiplie pas l’empreinte du processus. Le plafond propre à un type (`import` déclare 2) resserre cette limite au prochain démarrage du worker. |
| jobs | `poll_interval_s` | number | 5.0 | Nombre de secondes pendant lesquelles le worker attend entre deux passes de prise en charge. |
| jobs | `retention_days` | integer | 30 | Nombre de jours pendant lesquels les lignes de tâches dans un état terminal sont conservées. |
| jobs | `sweep_interval_s` | number | 30.0 | Intervalle entre deux balayages de leases expirés, en secondes. |
| localization | `default_language` | string | "en" | Langue appliquée aux comptes jusqu’à ce qu’ils choisissent la leur ; elle doit figurer dans la liste des langues autorisées par la plateforme. |
| localization | `default_timezone` | string | "auto" | Fuseau horaire appliqué aux comptes jusqu’à ce qu’ils choisissent le leur ; `auto` utilise le fuseau horaire du navigateur ; toute autre valeur doit être un nom IANA chargeable. |
| logs | `format` | string | "json" | Format de sortie des journaux : `text` ou `json`. |
| logs | `level` | string | "info" | Seuil de gravité minimal appliqué à chaque source. |
| logs | `stream` | string | "stdout" | Flux de sortie des journaux : `stdout` ou `stderr`. |
| lua | `instruction_limit` | integer | 1000000 | Budget d’instructions de la VM Lua par exécution de script. |
| lua | `memory_limit_mb` | integer | 32 | Limite de mémoire de la VM Lua, en MB. |
| lua | `time_limit_s` | number | 0.5 | Durée maximale d’exécution de la VM Lua, en secondes. |
| mail | `adapter` | string | "dev" | Adaptateur de distribution : `dev` écrit dans `stdout` ; `smtp` distribue via le sous-objet `smtp` ; la production refuse `dev`. |
| mail | `allow_dev_adapter_in_production` | boolean | false | Dérogation permettant à l’adaptateur `stdout` de démarrer en production. |
| mail | `from_address` | string | "no-reply@facet.local" | Adresse d’expéditeur des courriels sortants. |
| mail | `from_name` | string | "Facet" | Nom affiché dans l’en-tête From. |
| mail.smtp | `host` | string | "localhost" | Nom d’hôte du serveur SMTP ; obligatoire quand l’adaptateur est `smtp`. |
| mail.smtp | `password` | string | — | Mot de passe d’authentification SMTP. |
| mail.smtp | `port` | integer | 587 | Port du serveur SMTP. |
| mail.smtp | `use_tls` | boolean | true | Fait passer la connexion à STARTTLS. |
| mail.smtp | `username` | string | — | Identifiant d’authentification SMTP ; vide pour les relais ouverts. |
| mcp | `max_batch_ops` | integer | 25 | Nombre maximal d’opérations dans le tableau `ops` de l’outil de traitement par lots. |
| mcp | `max_concurrency_per_sid` | integer | 4 | Nombre d’appels MCP en cours autorisés par identifiant de session. |
| mcp | `max_response_bytes` | integer | 1048576 | Limite en octets appliquée aux résultats d’outils sérialisés. |
| mcp | `max_result_rows` | integer | 200 | Limite de lignes appliquée aux requêtes d’outils. |
| memory | `max_heap_mb` | integer | 0 | Plafond souple du tas en MiB, exporté sous `GC_MAXIMUM_HEAP_SIZE` par le point d’entrée avant le démarrage du serveur ; `0` laisse le ramasse-miettes (GC) sans limite. |
| metrics | `active_accounts_trim_cron` | string | "*/5 * * * *" | Planification de la tâche de purge des anciennes entrées de comptes actifs dans les métriques. |
| mutations | `coalesce_window_minutes` | integer | 3 | Fenêtre pendant laquelle les mises à jour du même acteur et du même canal fusionnent en une seule mutation ; `0` désactive cette fusion. |
| mutations | `compaction_cron` | string | "45 3 * * *" | Planification de la passe de compactage des mutations. |
| mutations | `retention_days` | integer | 180 | Nombre de jours d’historique des mutations avant que le compactage ne les fusionne en un instantané ; `0` conserve l’historique pour toujours. |
| mutations | `retention_overrides` | map | {} | Fenêtre de rétention par doctype, en jours, indexée par `domain.Doctype`. |
| notifications.email | `digest_cron` | string | "0 * * * *" | Planification du résumé des notifications par courriel. |
| notifications.email | `digest_max_items` | integer | 20 | Nombre maximal de notifications par courriel de résumé. |
| notifications.email | `digest_min_age_s` | integer | 120 | Âge minimal d’une notification avant son inclusion dans le résumé, en secondes. |
| notifications.email | `enabled` | boolean | true | Active l’envoi des courriels de notification. |
| notifications.email | `instant_delay_s` | integer | 60 | Délai avant un courriel de notification instantané, en secondes. |
| notifications.email | `max_age_hours` | integer | 24 | Âge au-delà duquel les notifications sont exclues du résumé, en heures. |
| packages | `max_bytes` | integer | 262144000 | Limite de téléversement d’une archive de package, en octets ; au-delà, les routes `plan`, `install` et `upgrade` renvoient une réponse `413`. |
| packages | `max_entries` | integer | 10000 | Nombre maximal d’entrées dans l’archive ZIP d’un package. |
| packages | `metadata_max_bytes` | integer | 1048576 | Taille maximale en octets d’un fichier de métadonnées ou d’un sidecar de package. |
| packages | `registry_index_max_bytes` | integer | 4194304 | Taille maximale en octets de la réponse et de l’entrée JSON de l’index du registre. |
| packages | `registry_readme_max_bytes` | integer | 1048576 | Taille maximale en octets d’une réponse README du registre. |
| packages | `registry_signature_max_bytes` | integer | 65536 | Taille maximale en octets d’une réponse de signature détachée. |
| packages | `registry_url` | string | "" | URL de base du registre statique signé de packages ; une valeur vide (la valeur par défaut) désactive le marketplace. |
| packages | `trusted_keys` | string list | [] | Clés publiques Ed25519 au format PEM acceptées par la vérification de signature en plus de la clé intégrée au binaire. |
| portable_archive | `max_document_entry_bytes` | integer | 8388608 | Taille maximale en octets d’une ligne JSONL ou d’un fichier de document dans une archive portable. |
| portable_archive | `max_entries` | integer | 100000 | Nombre maximal d’entrées lues dans une archive portable. |
| portable_archive | `max_expanded_bytes` | integer | 1073741824 | Taille totale maximale des fichiers extraits d’une archive portable, en octets. |
| portable_archive | `max_metadata_bytes` | integer | 16777216 | Taille maximale en octets de chaque entrée de métadonnées d’une archive portable. |
| portable_bulk | `chunk_bytes` | integer | 16777216 | Budget en octets d’un lot d’import en masse portable. |
| portable_bulk | `chunk_rows` | integer | 5000 | Nombre maximal de lignes de documents dans un lot d’import en masse portable. |
| portable_bulk | `cli_max_chunk_bytes` | integer | 67108864 | Nombre maximal d’octets autorisé pour un lot demandé par la CLI d’import en masse portable. |
| portable_bulk | `cli_max_chunk_rows` | integer | 50000 | Nombre maximal de lignes autorisé pour un lot demandé par la CLI d’import en masse portable. |
| portable_bulk | `max_row_bytes` | integer | 8388608 | Taille maximale en octets d’une ligne dans un import en masse portable. |
| portable_export | `batch_bytes` | integer | 8388608 | Budget en octets d’un lot d’export portable. |
| portable_export | `batch_rows` | integer | 1000 | Nombre maximal de lignes de documents dans un lot d’export portable. |
| portable_export | `max_row_bytes` | integer | 8388608 | Taille maximale en octets d’une ligne dans un export portable. |
| secrets | `bcrypt_cost` | integer | 12 | Paramètre de coût pour les payloads en mode hachage. |
| secrets | `master_key` | string | required | Clé AES-256 encodée en Base64 pour le magasin de secrets ; la production la fournit via `!env SECRETS_MASTER_KEY`. |
| secrets | `prune_after_days` | integer | 30 | Nombre de jours pendant lesquels les lignes scellées sont conservées avant leur suppression par la tâche de purge. |
| secrets | `prune_cron` | string | "45 4 * * *" | Planification de la purge du magasin de secrets. |
| secrets | `staging_ttl_seconds` | integer | 900 | TTL des identifiants de secrets préparés, en secondes. |
| sidecar | `reconcile_cron` | string | "0 */1 * * *" | Planification de la tâche de réconciliation des orphelins sidecar. |
| tombstone | `content_retention_days` | integer | 30 | Nombre de jours pendant lesquels un document supprimé conserve son payload ; `0` le conserve pour toujours. |
| tombstone | `prune_cron` | string | "15 4 * * *" | Planification de la purge du contenu des tombstones. |
| webhook | `allow_insecure_urls` | boolean | false | Si la valeur est `true`, autorise les cibles de webhook non-https. |
| webhook | `allowed_hosts` | string list | [] | Hôtes cibles que le garde-fou du réseau privé laisse passer même si leur résolution aboutit à une adresse privée. |
| webhook | `backoff_seconds` | integer list | [10, 60, 300, 1800, 7200] | Délais de nouvelle tentative, en secondes. |
| webhook | `max_attempts` | integer | 5 | Nombre de tentatives avant l’échec définitif de la distribution. |
| webhook | `reconcile_cron` | string | "7 */1 * * *" | Planification du réconciliateur de mise en file des webhooks. |
| webhook | `reconcile_window_hours` | integer | 24 | Fenêtre rétrospective du réconciliateur ; cette valeur doit rester inférieure à `jobs.retention_days`. |
| webhook | `timeout_s` | integer | 10 | Timeout de connexion et de lecture d’un POST sortant, en secondes. |
| websocket.collection | `max_subscribers_per_doctype` | integer | 32 | Limite du nombre d’abonnés à une collection par canal de diffusion de doctype. |
| write_limiter | `bulk_burst` | integer | 0 | Tokens d’écriture en masse admis simultanément ; `0` avec un taux d’écriture en masse positif signifie deux fois ce taux. |
| write_limiter | `bulk_rate` | number | 0.0 | Écritures en masse par seconde ; `0` avec un taux positif partage le limiteur interactif. |
| write_limiter | `burst` | integer | 0 | Tokens interactifs admis simultanément ; `0` avec un taux positif signifie deux fois le taux. |
| write_limiter | `max_concurrency` | integer | 0 | Limite des transactions lecture-écriture en cours ; `0` signifie illimité. |
| write_limiter | `max_wait_ms` | integer | 2000 | Délai maximal d’attente d’une réservation interactive soumise à une rate limit avant une réponse `429`, en millisecondes. |
| write_limiter | `rate` | number | 0.0 | Écritures interactives par seconde et par instance ; `0` désactive le limiteur. |
| write_limiter | `replicas` | integer | 1 | Nombre d’instances Facet identiques qui partagent le budget d’écriture ; les taux sont divisés par ce nombre. |

Certaines valeurs peuvent venir de l’environnement plutôt que du fichier :

- `DATABASE_URL` — pool de connexions unique conservé pour assurer la rétrocompatibilité, utilisé quand la section `database.cluster` est absente.
- `ARTIFACT_GRANT_SECRET` et `ARTIFACT_GRANT_SECRET_PREVIOUS` — le service les lit quand les clés YAML correspondantes sont absentes.
- `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_ENDPOINT` — le service les lit quand les clés `artifact.storage` correspondantes sont absentes.

Plusieurs clés sont validées au chargement ; une valeur incorrecte fait échouer le démarrage. Exemples :

- `logs.level` et `logs.format`
- `iam.mfa.enforcement` et `iam.auth.mode`
- `webhook.reconcile_window_hours` par rapport à `jobs.retention_days`
- la longueur de `secrets.master_key`

## Voir aussi

- [Fichiers de configuration](/fr/admin/configure/configuration-files/)