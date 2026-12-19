---
title: CLI facet
description: Toutes les commandes du CLI facet, avec leur rôle et leur gestion des options.
audience: [developer, operator]
features: [PLT-11, IAM-12, DOM-18]
type: reference
sidebar:
  order: 2
verified_at: 008dd880
---

> Généré depuis `src/cli/commands.cr` par `make gen-docs-cli`. Ne modifiez pas ce fichier à la main.

Un responsable de maintenance exécute des tâches ponctuelles sur une instance en fonctionnement. Par exemple, il réinitialise une base de dev, crée un administrateur, fixe le mode d’authentification ou reprojette un doctype. Le tableau liste chaque commande `facet` avec son rôle et sa gestion des options. La page L2 [Amorçage](/fr/admin/install/bootstrap/) explique le flux d’amorçage que ces commandes pilotent.

Un seul appel `facet` peut enchaîner plusieurs commandes : `facet db_reset --yes seed:dev`.
Une commande qui consomme ses propres options traite tous les tokens suivants comme des options.
Une telle commande doit donc être la dernière de la chaîne.
Les autres commandes acceptent seulement leurs options précédées d’un tiret ; la chaîne continue ensuite.
`server` est la commande par défaut et démarre le serveur HTTP.

| Commande | Objectif | Options |
|---|---|---|
| `accounts:create` | Créer un compte et afficher un mot de passe à usage unique (à exécuter seule pour passer l’e-mail et les options) | consomme ses propres options |
| `accounts:list` | Lister les comptes (id, email, display name, status, roles) | — |
| `artifacts:prune` | Marquer comme supprimés les artefacts sans propriétaire actif ni référence récente (ou les supprimer définitivement avec `--hard`) | consomme ses propres options |
| `artifacts:reconcile` | Supprimer les objets orphelins du stockage d’artefacts (à exécuter seule pour passer les options) | consomme ses propres options |
| `artifacts:revoke` | Révoquer toutes les URL signées d’un artefact (à exécuter seule pour passer l’id de l’artefact) | consomme ses propres options |
| `auth:mode` | Fixer le mode d’authentification sur le document SystemSettings (à exécuter seule : `facet auth:mode {hybrid\|oidc_only}`) | consomme ses propres options |
| `cron:list` | Lister les tâches cron de démarrage (id, config key, schedule, next run) | — |
| `db_reset` | Supprimer, recréer et migrer la base de données (demande une confirmation ; --yes l’ignore) | — |
| `doctype:migrate-retry` | Relancer la migration à la demande des documents bloqués par le marqueur meta.migration_error | consomme ses propres options |
| `doctype:reproject` | Reprojeter les colonnes search/links/display_name d’un doctype pour chaque document non supprimé | consomme ses propres options |
| `domain:export` | Exporter une définition de domaine vers un répertoire ou une archive .tar.gz (à exécuter seule pour passer les options) | consomme ses propres options |
| `domain:import` | Importer une définition de domaine depuis un répertoire ou une archive .tar.gz (à exécuter seule pour passer les options) | consomme ses propres options |
| `index:retry` | Relancer les créations d’index ayant échoué (à exécuter seule pour passer les options) | consomme ses propres options |
| `keys:create` | Créer une clé API personnelle pour un compte (à exécuter seule pour passer l’e-mail et les options) | consomme ses propres options |
| `migrate` | Exécuter les migrations de la base de données | — |
| `migrate:down` | Annuler les migrations appliquées (à exécuter seule pour passer une cible) | consomme ses propres options |
| `package:build` | Assembler un paquet .facet-pkg à partir d’un répertoire source (à exécuter seule pour passer les options) | consomme ses propres options |
| `package:install` | Installer un paquet .facet-pkg (ou son répertoire) dans la base de données (à exécuter seule pour passer les options) | consomme ses propres options |
| `package:sign` | Signer un paquet .facet-pkg avec une clé Ed25519 et écrire `<archive>.sig` (à exécuter seule pour passer les options) | consomme ses propres options |
| `package:uninstall` | Désinstaller un paquet par son nom (à exécuter seule pour passer les options) | consomme ses propres options |
| `package:upgrade` | Mettre à niveau un paquet installé à partir d’un .facet-pkg (ou de son répertoire) (à exécuter seule pour passer les options) | consomme ses propres options |
| `roles:add` | Attribuer un rôle à un compte (à exécuter seule pour passer le compte et le rôle) | consomme ses propres options |
| `roles:list` | Lister les rôles (id, name) | — |
| `seed:admin` | Créer le premier administrateur avec un mot de passe à usage unique généré (à exécuter seule pour passer l’e-mail) | consomme ses propres options |
| `seed:core` | Initialiser les doctypes core et le registre des devises (opération idempotente et non destructive) | — |
| `seed:dev` | Créer l’administrateur de dev (admin@example.tld / admin, commande refusée si APP_ENV=production) | — |
| `server` | Démarrer le serveur HTTP (commande par défaut ; exécution longue, à placer en fin de chaîne) | — |
| `version` | Afficher la version de Facet | — |

## Voir aussi

- [Amorçage et tâches CLI](/fr/admin/install/bootstrap/)
- [Premiers pas avec le CLI dev](/fr/build/apps/quickstart/)
