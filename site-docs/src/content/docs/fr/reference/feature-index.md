---
title: Index des fonctionnalités
description: Chaque identifiant de fonctionnalité de l’inventaire, avec les pages qui le couvrent.
audience: [developer, operator]
type: reference
features: []
verified_at: eccc9f8
---

> Généré depuis `site-docs/inventory.yml` par `make gen-docs-feature-index`. Ne modifiez pas ce fichier à la main.

Un rédacteur ou un relecteur cherche les pages qui documentent une fonctionnalité ou celles qu’une modification doit toucher. Ce tableau associe chaque identifiant de fonctionnalité de l’inventaire (170 fonctionnalités dans 11 domaines) aux pages de documentation qui le couvrent. Il est généré à partir des métadonnées des pages. Le contrôle de couverture du build exige que chaque identifiant apparaisse sur au moins une page ou figure dans la liste d’exclusion de `site-docs/coverage-exclude.yml`. Un tiret signifie qu’aucune page ne cite encore l’identifiant.

## AI — assistants, outils d’agent, MCP

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| AI-01 | Assistant de l’espace de travail | [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/), [Interroger l’assistant](/fr/use/assistant/) |
| AI-02 | Assistant de construction de domaines | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Construire avec l’assistant](/fr/build/model/in-app/build-with-assistant/), [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) |
| AI-03 | Assistant par app | [Intégrer l’assistant à votre app](/fr/build/apps/host/embed-assistant/), [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) |
| AI-04 | Catalogue d’outils d’agent | [Ce que les agents peuvent faire](/fr/build/apps/agents/agent-tools/), [Connecter un agent IA](/fr/build/first-hour/connect-an-agent/), [Outils d’agent](/fr/reference/agent-tools/) |
| AI-05 | Serveur de ressources MCP | [Connecter des agents par MCP](/fr/build/apps/agents/mcp/), [Connecter un agent IA](/fr/build/first-hour/connect-an-agent/), [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) |
| AI-06 | Corpus de skills | [Ce que les agents peuvent faire](/fr/build/apps/agents/agent-tools/), [Bâtir des apps avec un agent de code](/fr/build/apps/agents/coding-agents/), [Construire avec l’assistant](/fr/build/model/in-app/build-with-assistant/), [Bâtir des domaines avec un agent](/fr/build/model/in-files/with-a-coding-agent/) |
| AI-07 | Registre d’utilisation et limites | [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/), [Gouverner l’assistant](/fr/admin/assistant/govern/), [Assistant et permissions](/fr/admin/under-the-hood/ai-and-permissions/), [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) |
| AI-08 | Configuration de l’assistant | [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/), [Gouverner l’assistant](/fr/admin/assistant/govern/), [Assistant et permissions](/fr/admin/under-the-hood/ai-and-permissions/), [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/) |
| AI-09 | Nettoyage des tours obsolètes | [Connecter un modèle de langage](/fr/admin/assistant/connect-a-model/) |
| AI-10 | Titres de conversation | [Interroger l’assistant](/fr/use/assistant/) |
| AI-11 | Directive sur la langue de réponse | [Interroger l’assistant](/fr/use/assistant/) |

## APP — apps enregistrées, OAuth, hébergement, SDK

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| APP-01 | Registre des apps | [Enregistrer une app](/fr/build/apps/connect/register/), [Comment fonctionnent les apps sur Facet](/fr/build/apps/how-apps-work/), [Démarrage rapide](/fr/build/apps/quickstart/), [Livrez votre première app](/fr/build/first-hour/first-app/), [Apps rapides à créer et à remplacer](/fr/discover/how-it-works/apps/) |
| APP-02 | Serveur d’autorisation OAuth 2.1 | [Connexion utilisateur : OAuth 2.1 + PKCE](/fr/build/apps/connect/user-login/), [Démarrage rapide](/fr/build/apps/quickstart/), [Livrez votre première app](/fr/build/first-hour/first-app/) |
| APP-03 | Liaison des preuves DPoP | [Lier les tokens à votre app (DPoP)](/fr/build/apps/connect/dpop/) |
| APP-04 | Enregistrement dynamique des clients | [Connecter des agents par MCP](/fr/build/apps/agents/mcp/), [Connecter un agent IA](/fr/build/first-hour/connect-an-agent/) |
| APP-05 | Écran de consentement | [Connexion utilisateur : OAuth 2.1 + PKCE](/fr/build/apps/connect/user-login/), [Livrez votre première app](/fr/build/first-hour/first-app/) |
| APP-06 | Hébergement d’apps | [Exécuter avec des conteneurs](/fr/admin/install/containers/), [Passer en production](/fr/admin/install/production/), [Déployer votre app sur Facet](/fr/build/apps/host/deploy/), [Livrez votre première app](/fr/build/first-hour/first-app/), [Apps rapides à créer et à remplacer](/fr/discover/how-it-works/apps/) |
| APP-07 | Clés API d’app et comptes de service | [Apps backend et comptes de service](/fr/build/apps/connect/backend-apps/) |
| APP-08 | CORS pour les origines enregistrées | [Origines autorisées et CORS](/fr/build/apps/connect/cors/) |
| APP-09 | CLI de développement | [Déployer votre app sur Facet](/fr/build/apps/host/deploy/), [Démarrage rapide](/fr/build/apps/quickstart/), [Livrez votre première app](/fr/build/first-hour/first-app/), [CLI des apps Facet](/fr/reference/cli-npm/) |
| APP-10 | SDK TypeScript | [Le SDK TypeScript](/fr/build/apps/data/sdk/), [Livrez votre première app](/fr/build/first-hour/first-app/) |
| APP-11 | Intégration du chat | [Intégrer l’assistant à votre app](/fr/build/apps/host/embed-assistant/) |
| APP-12 | Lanceur d’apps du tableau de bord | [Le tableau de bord](/fr/use/first-day/dashboard/) |
| APP-13 | Endpoint de découverte de l’app | [Lire le schéma de l’app](/fr/build/apps/data/schema/), [Le SDK TypeScript](/fr/build/apps/data/sdk/) |

## AUD — journal des mutations, audit, retour arrière

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| AUD-01 | Journal des mutations append-only | [Le journal des mutations](/fr/admin/under-the-hood/change-log/), [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-02 | Consultation d’audit | [Voir qui a fait quoi](/fr/admin/history/audit/), [Sécurité et gouvernance](/fr/discover/security/), [Historique et retour arrière](/fr/use/documents/history-undo/) |
| AUD-03 | Caviardage d’audit | [Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-04 | Retour arrière | [Revenir en arrière](/fr/admin/history/roll-back/), [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/), [Sécurité et gouvernance](/fr/discover/security/), [Historique et retour arrière](/fr/use/documents/history-undo/) |
| AUD-05 | Fusion à l’écriture | [Rétention : ce qui est gardé](/fr/admin/history/retention/), [Le journal des mutations](/fr/admin/under-the-hood/change-log/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-06 | Compactage lié à la rétention | [Rétention : ce qui est gardé](/fr/admin/history/retention/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-07 | Rétention des tombstones | [Rétention : ce qui est gardé](/fr/admin/history/retention/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-08 | Métadonnées de provenance et de cause | [Voir qui a fait quoi](/fr/admin/history/audit/), [Le journal des mutations](/fr/admin/under-the-hood/change-log/), [Sécurité et gouvernance](/fr/discover/security/) |
| AUD-09 | Retour arrière à l’échelle du cluster | [Sécurité et gouvernance](/fr/discover/security/) |

## AUT — événements, hooks, webhooks, tâches de fond, notifications, courriel

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| AUT-01 | Bus d’événements | [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/), [Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/) |
| AUT-02 | Hooks d’événements de domaine | [Hooks d’événement et planifiés](/fr/build/model/automation/event-hooks/) |
| AUT-03 | Webhooks sortants | [Envoyer des webhooks](/fr/build/model/automation/webhooks/), [Payloads des webhooks](/fr/reference/webhook-payloads/) |
| AUT-04 | Tâches de fond | [Performances et dimensionnement](/fr/admin/install/performance/), [Tâches de fond et cron](/fr/admin/keep-running/jobs-cron/) |
| AUT-05 | Planificateur cron et maintenance | [Tâches de fond et cron](/fr/admin/keep-running/jobs-cron/), [Événements et garanties de livraison](/fr/admin/under-the-hood/events-and-delivery/) |
| AUT-06 | Notifications dans l’app | [Notifications et mentions](/fr/build/model/automation/notifications/), [Notifications](/fr/use/notifications/) |
| AUT-07 | Courriel sortant | [Courriel sortant](/fr/admin/configure/email/) |
| AUT-08 | Moteur de script Lua | [Hooks d’événement et planifiés](/fr/build/model/automation/event-hooks/), [API Lua](/fr/reference/lua-api/) |
| AUT-09 | Événements de changement des enfants d’un agrégat | [Hooks d’événement et planifiés](/fr/build/model/automation/event-hooks/) |
| AUT-10 | CLI de liste des tâches cron | [Tâches de fond et cron](/fr/admin/keep-running/jobs-cron/) |

## DOC — plan de données des documents

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| DOC-01 | CRUD des documents | [Utiliser l’API REST](/fr/build/apps/data/rest-api/), [Documents, doctypes et projections](/fr/build/deeper/documents-and-projections/), [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/) |
| DOC-02 | Grammaire des listes et des filtres | [Utiliser l’API REST](/fr/build/apps/data/rest-api/), [Opérateurs de filtre](/fr/reference/filter-operators/) |
| DOC-03 | Agrégats | [Utiliser l’API REST](/fr/build/apps/data/rest-api/) |
| DOC-04 | Cache ETag | [Utiliser l’API REST](/fr/build/apps/data/rest-api/) |
| DOC-05 | Liens et références entrantes | [Relier des documents entre eux](/fr/build/model/relations/references-links/) |
| DOC-06 | Recherche entre doctypes | [Rechercher depuis une app](/fr/build/apps/data/search/), [Recherche et palette de commandes](/fr/use/finding/search/) |
| DOC-07 | Création atomique d’un parent et de ses enfants | [Documents parents et enfants](/fr/build/model/relations/parent-child/) |
| DOC-08 | Copie de document | [Le journal des mutations](/fr/admin/under-the-hood/change-log/) |
| DOC-09 | Champs en écriture seule et champs secrets | [Champs secrets et en écriture seule](/fr/build/model/data/secret-fields/), [Sécurité et gouvernance](/fr/discover/security/) |
| DOC-10 | Validation des références | [Relier des documents entre eux](/fr/build/model/relations/references-links/) |
| DOC-11 | Import et export de documents | [Import/export en masse via l’API](/fr/build/apps/data/bulk-import-export/), [Importer et exporter des données](/fr/use/documents/import-export/) |
| DOC-12 | Mises à jour en temps réel | [Mises à jour en direct](/fr/build/apps/data/realtime/) |
| DOC-13 | Valeurs par défaut et normalisation des champs | [Choisir les types de champs](/fr/build/model/data/field-types/), [Types de champs](/fr/reference/field-types/), [Consulter et modifier un document](/fr/use/documents/view-and-edit/) |
| DOC-14 | Grammaire des listes enfants | [Utiliser l’API REST](/fr/build/apps/data/rest-api/) |
| DOC-15 | Tokens d’app sur WebSocket | [Mises à jour en direct](/fr/build/apps/data/realtime/) |

## DOM — domaines, doctypes, conception de schémas

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| DOM-01 | Domaines | [L’isolation entre domaines](/fr/build/deeper/domain-isolation/), [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/), [Domaines : chaque métier, ses données](/fr/discover/how-it-works/domains/) |
| DOM-02 | Cycle de vie du brouillon et de la publication | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [De la dev à la production](/fr/build/model/dev-to-production/), [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/), [Le fonctionnement des brouillons](/fr/build/model/in-app/how-drafts-work/), [Choisir sa façon de construire](/fr/build/model/), [Domaines : chaque métier, ses données](/fr/discover/how-it-works/domains/) |
| DOM-03 | Doctypes | [Documents, doctypes et projections](/fr/build/deeper/documents-and-projections/), [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Concevoir un doctype](/fr/build/model/data/design-doctypes/), [Schéma de définition de doctype](/fr/reference/doctype-schema/) |
| DOM-04 | Système de types de champs | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Choisir les types de champs](/fr/build/model/data/field-types/), [Types de champs](/fr/reference/field-types/) |
| DOM-05 | Composition (parent et enfants) | [Documents parents et enfants](/fr/build/model/relations/parent-child/) |
| DOM-06 | Sidecars | [Commentaires et pièces jointes](/fr/build/model/relations/comments-attachments/), [Documents : enregistrements et mémoire](/fr/discover/how-it-works/documents/), [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/) |
| DOM-07 | Actions nommées | [Ajouter des actions à un doctype](/fr/build/model/behaviour/named-actions/) |
| DOM-08 | Scripts de cycle de vie | [Scripts et garde-fous](/fr/build/model/behaviour/scripts-and-guards/), [API Lua](/fr/reference/lua-api/) |
| DOM-09 | Champs calculés | [Champs calculés](/fr/build/model/data/computed-fields/) |
| DOM-10 | Identifiants séquentiels | [Identifiants et contraintes d’unicité](/fr/build/model/data/identifiers-uniqueness/) |
| DOM-11 | Contraintes d’unicité | [Identifiants et contraintes d’unicité](/fr/build/model/data/identifiers-uniqueness/) |
| DOM-12 | Périmètres nommés | [Les périmètres de lignes](/fr/admin/people/row-scopes/), [Les périmètres nommés](/fr/build/model/access/named-scopes/) |
| DOM-13 | Éditeurs de domaine | [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) |
| DOM-14 | Grants de domaine | [Réplication entre domaines](/fr/build/deeper/cross-domain-replication/), [L’isolation entre domaines](/fr/build/deeper/domain-isolation/), [Partager des données entre domaines](/fr/build/model/relations/across-domains/), [Domaines : chaque métier, ses données](/fr/discover/how-it-works/domains/) |
| DOM-15 | Bundles de domaines portables | [Le même domaine en fichiers](/fr/build/first-hour/first-domain-in-files/), [Déplacer des domaines avec des bundles](/fr/build/model/bundles/), [De la dev à la production](/fr/build/model/dev-to-production/), [La disposition des fichiers d’un domaine](/fr/build/model/in-files/domain-files/) |
| DOM-16 | Diagnostics de définition | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Vérifier avant de publier](/fr/build/model/in-app/check-before-publish/), [Le fonctionnement des brouillons](/fr/build/model/in-app/how-drafts-work/) |
| DOM-17 | Migration à la demande des documents | [Évolution du schéma à la demande](/fr/build/deeper/schema-evolution/), [Modifier un domaine réel sans risque](/fr/build/model/change-a-live-domain/) |
| DOM-18 | CLI de reprojection | [Modifier un domaine réel sans risque](/fr/build/model/change-a-live-domain/), [CLI facet](/fr/reference/cli-facet/) |
| DOM-19 | Watcher de domaines de dev | [Le même domaine en fichiers](/fr/build/first-hour/first-domain-in-files/), [De la dev à la production](/fr/build/model/dev-to-production/), [Vérifier avant de publier](/fr/build/model/in-app/check-before-publish/), [La disposition des fichiers d’un domaine](/fr/build/model/in-files/domain-files/), [Le watcher de domaines](/fr/build/model/in-files/domain-watcher/), [Bâtir des domaines avec un agent](/fr/build/model/in-files/with-a-coding-agent/), [Choisir sa façon de construire](/fr/build/model/) |
| DOM-20 | Schéma du domaine | [Votre domaine en schéma](/fr/build/model/views/schematic/) |
| DOM-21 | CollectionView | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Listes, kanban et calendriers](/fr/build/model/views/lists-boards-calendars/), [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |
| DOM-22 | Modèles de vue DocumentView | [Concevoir les pages document](/fr/build/model/views/document-pages/), [Schéma du modèle DVT](/fr/reference/dvt-schema/), [Contexte des modèles Jinja2](/fr/reference/jinja2-context/) |
| DOM-23 | Modèles Jinja2 pour les colonnes dérivées | [Documents, doctypes et projections](/fr/build/deeper/documents-and-projections/), [Libellés et texte de recherche](/fr/build/model/views/names-and-search/), [Contexte des modèles Jinja2](/fr/reference/jinja2-context/) |
| DOM-24 | Initialisation du core | [Premier démarrage et amorçage](/fr/admin/install/bootstrap/), [Installer l’environnement de dev](/fr/build/dev-environment/), [Lancer Facet](/fr/build/first-hour/run-facet/) |
| DOM-25 | Réplication de champs entre domaines | [Réplication entre domaines](/fr/build/deeper/cross-domain-replication/), [Partager des données entre domaines](/fr/build/model/relations/across-domains/) |
| DOM-26 | Console de maintenance des doctypes | [Évolution du schéma à la demande](/fr/build/deeper/schema-evolution/) |
| DOM-27 | Migration immédiate des documents | [Évolution du schéma à la demande](/fr/build/deeper/schema-evolution/) |
| DOM-28 | CLI de relance des migrations | [Évolution du schéma à la demande](/fr/build/deeper/schema-evolution/) |
| DOM-29 | Écran initial des vues de collection | [Listes, kanban et calendriers](/fr/build/model/views/lists-boards-calendars/) |
| DOM-30 | Épinglage des vues de collection | [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |
| DOM-31 | Brouillon à partir d’un domaine réel | [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) |
| DOM-32 | Contrôle des colonnes kanban | [Listes, kanban et calendriers](/fr/build/model/views/lists-boards-calendars/) |

## FE — surfaces SPA de l’espace de travail

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| FE-01 | Écrans d’authentification | [Lancer Facet](/fr/build/first-hour/run-facet/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| FE-02 | Tableau de bord | [Le tableau de bord](/fr/use/first-day/dashboard/), [Visite de l’espace de travail](/fr/use/first-day/) |
| FE-03 | Surfaces de liste | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |
| FE-04 | Page détail de document | [Concevoir les pages document](/fr/build/model/views/document-pages/), [Commentaires et pièces jointes](/fr/use/documents/comments-attachments/), [Consulter et modifier un document](/fr/use/documents/view-and-edit/) |
| FE-05 | Formulaire de document | [Consulter et modifier un document](/fr/use/documents/view-and-edit/) |
| FE-06 | Historique et retour arrière | [Historique et retour arrière](/fr/use/documents/history-undo/) |
| FE-07 | Palette de commandes | [Recherche et palette de commandes](/fr/use/finding/search/), [Visite de l’espace de travail](/fr/use/first-day/) |
| FE-08 | Raccourcis clavier | [Raccourcis clavier](/fr/use/finding/keyboard-shortcuts/), [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |
| FE-09 | Interface de notifications | [Notifications](/fr/use/notifications/) |
| FE-10 | Builder | [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/), [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) |
| FE-11 | Configuration des accès | [Gérer les comptes](/fr/admin/people/accounts/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/) |
| FE-12 | Configuration des apps | [Ce que les apps peuvent atteindre](/fr/admin/apps-access/app-grants/), [Enregistrer une app](/fr/build/apps/connect/register/) |
| FE-13 | Configuration des domaines | [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) |
| FE-14 | Configuration de la plateforme | [Paramètres système](/fr/admin/configure/system-settings/), [Le SSO avec OIDC](/fr/admin/people/sso/) |
| FE-15 | Configuration des devises | [Devises](/fr/admin/configure/currencies/) |
| FE-16 | Configuration de l’audit | [Voir qui a fait quoi](/fr/admin/history/audit/) |
| FE-17 | Paramètres | [Vos paramètres et clés API](/fr/use/account/) |
| FE-18 | Interface d’import et d’export | [Importer et exporter des données](/fr/use/documents/import-export/) |
| FE-19 | Visite de bienvenue | [Lancer Facet](/fr/build/first-hour/run-facet/), [Visite de l’espace de travail](/fr/use/first-day/) |
| FE-20 | Internationalisation | [Langues](/fr/admin/configure/languages/) |
| FE-21 | Page de consentement OAuth | [Connexion utilisateur : OAuth 2.1 + PKCE](/fr/build/apps/connect/user-login/) |
| FE-22 | Interface de chat de l’assistant | [Interroger l’assistant](/fr/use/assistant/) |
| FE-23 | Vue grille | [Listes, kanban et calendriers](/fr/build/model/views/lists-boards-calendars/), [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |
| FE-24 | Tiroir d’aperçu | [Consulter et modifier un document](/fr/use/documents/view-and-edit/) |
| FE-25 | Mode corbeille et restauration | [Listes, filtres et vues enregistrées](/fr/use/finding/lists-and-views/) |

## IAM — identité et authentification

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| IAM-01 | Connexion par mot de passe et sessions | [Sessions et verrouillages](/fr/admin/people/sessions-lockouts/), [Sécurité et gouvernance](/fr/discover/security/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| IAM-02 | Rotation des refresh tokens et détection de leur réutilisation | [Sessions et verrouillages](/fr/admin/people/sessions-lockouts/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-03 | MFA avec TOTP et codes de secours | [Imposer le MFA](/fr/admin/people/mfa/), [Sécurité et gouvernance](/fr/discover/security/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| IAM-04 | Changement de mot de passe imposé | [Sécurité et gouvernance](/fr/discover/security/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| IAM-05 | Réinitialisation du mot de passe en libre-service | [Sécurité et gouvernance](/fr/discover/security/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| IAM-06 | Invitations et mots de passe temporaires | [Gérer les comptes](/fr/admin/people/accounts/), [Personnes et accès](/fr/admin/people/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-07 | Cycle de vie des comptes | [Gérer les comptes](/fr/admin/people/accounts/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-08 | SSO OIDC entrant | [Le SSO avec OIDC](/fr/admin/people/sso/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-09 | Clés API statiques | [Clés d’API](/fr/admin/apps-access/api-keys/), [Sécurité et gouvernance](/fr/discover/security/), [Vos paramètres et clés API](/fr/use/account/) |
| IAM-10 | Limitation des connexions et verrouillage | [Sessions et verrouillages](/fr/admin/people/sessions-lockouts/), [Sécurité et gouvernance](/fr/discover/security/), [Connexion, MFA et mot de passe](/fr/use/first-day/sign-in/) |
| IAM-11 | Gestion des sessions | [Sessions et verrouillages](/fr/admin/people/sessions-lockouts/), [Sécurité et gouvernance](/fr/discover/security/), [Vos paramètres et clés API](/fr/use/account/) |
| IAM-12 | CLI d’amorçage | [Premier démarrage et amorçage](/fr/admin/install/bootstrap/), [Passer en production](/fr/admin/install/production/), [Installer l’environnement de dev](/fr/build/dev-environment/), [Lancer Facet](/fr/build/first-hour/run-facet/), [Sécurité et gouvernance](/fr/discover/security/), [CLI facet](/fr/reference/cli-facet/) |
| IAM-13 | Journal des connexions | [Voir qui a fait quoi](/fr/admin/history/audit/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-14 | Endpoint d’identité de l’appelant | [Pourquoi un seul rôle à la fois](/fr/admin/under-the-hood/one-role-at-a-time/), [Adapter l’interface au manifeste](/fr/build/apps/connect/permission-manifest/), [Sécurité et gouvernance](/fr/discover/security/) |
| IAM-15 | Comptes de service | [Sécurité et gouvernance](/fr/discover/security/) |

## PLT — plateforme, opérations, observabilité

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| PLT-01 | Configuration YAML | [Fichiers de configuration](/fr/admin/configure/configuration-files/), [Installer l’environnement de dev](/fr/build/dev-environment/), [Lancer Facet](/fr/build/first-hour/run-facet/), [Clés du fichier de configuration](/fr/reference/config-keys/) |
| PLT-02 | Paramètres système | [Paramètres système](/fr/admin/configure/system-settings/), [Imposer le MFA](/fr/admin/people/mfa/), [Clés des paramètres système](/fr/reference/system-settings-keys/) |
| PLT-03 | Stockage des secrets | [Sauvegarde et restauration](/fr/admin/keep-running/backup-restore/), [Champs secrets et en écriture seule](/fr/build/model/data/secret-fields/) |
| PLT-04 | Stockage des artefacts | [Stockage des fichiers](/fr/admin/configure/file-storage/), [Sauvegarde et restauration](/fr/admin/keep-running/backup-restore/), [Téléverser et servir des fichiers](/fr/build/apps/data/files/), [Fichiers dans les champs](/fr/build/model/data/files/) |
| PLT-05 | Index gérés | [Performances et dimensionnement](/fr/admin/install/performance/), [Index](/fr/admin/keep-running/indexes/) |
| PLT-06 | Sondes de santé | [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/), [Noms des sondes et métriques](/fr/reference/health-metrics-names/) |
| PLT-07 | Métriques | [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/), [Noms des sondes et métriques](/fr/reference/health-metrics-names/) |
| PLT-08 | Traçage OpenTelemetry | [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) |
| PLT-09 | Journalisation structurée | [Santé, métriques et journaux](/fr/admin/keep-running/monitoring/) |
| PLT-10 | Topologie de la base de données | [Fichiers de configuration](/fr/admin/configure/configuration-files/), [Prérequis système](/fr/admin/install/requirements/) |
| PLT-11 | Migrations | [Passer en production](/fr/admin/install/production/), [Migrations de base de données](/fr/admin/keep-running/migrations/), [Mettre à niveau Facet](/fr/admin/keep-running/upgrades/), [CLI facet](/fr/reference/cli-facet/) |
| PLT-12 | Spécification OpenAPI | [Utiliser l’API REST](/fr/build/apps/data/rest-api/), [API REST](/fr/reference/rest-api/) |
| PLT-13 | Garde-fous d’admission HTTP | [Performances et dimensionnement](/fr/admin/install/performance/), [Utiliser l’API REST](/fr/build/apps/data/rest-api/), [Réponses d’erreur](/fr/reference/error-responses/) |
| PLT-14 | Registre des devises et calculs monétaires | [Devises](/fr/admin/configure/currencies/) |
| PLT-15 | Arrêt propre | [Mettre à niveau Facet](/fr/admin/keep-running/upgrades/) |
| PLT-16 | Images de conteneurs | [Exécuter avec des conteneurs](/fr/admin/install/containers/), [Passer en production](/fr/admin/install/production/), [Prérequis système](/fr/admin/install/requirements/), [Installer l’environnement de dev](/fr/build/dev-environment/), [Lancer Facet](/fr/build/first-hour/run-facet/) |
| PLT-17 | Stockage des paramètres de compte | [Clés des paramètres de compte](/fr/reference/account-settings-keys/), [Vos paramètres et clés API](/fr/use/account/) |
| PLT-18 | Routage vers une réplique de lecture | [Répartir les lectures sur une réplique](/fr/admin/configure/read-replica/) |

## RBC — autorisation et gouvernance

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| RBC-01 | Rôles | [Personnes et accès](/fr/admin/people/), [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/), [Rôles, niveaux et garde-fou](/fr/admin/people/who-can-change-roles/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/), [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/), [Sécurité et gouvernance](/fr/discover/security/), [Syntaxe des lignes de permission](/fr/reference/permission-syntax/) |
| RBC-02 | Attribution et élection des rôles | [Affecter les rôles et l’élection](/fr/admin/people/assign-roles/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/), [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-03 | Application des autorisations de lecture | [Application des autorisations](/fr/admin/under-the-hood/how-access-is-enforced/), [Sécurité et gouvernance](/fr/discover/security/), [Syntaxe des lignes de permission](/fr/reference/permission-syntax/) |
| RBC-04 | Étiquettes de visibilité des champs | [Visibilité des champs par étiquettes](/fr/admin/people/hidden-fields/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/), [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-05 | Périmètres de lignes | [Les périmètres de lignes](/fr/admin/people/row-scopes/), [Donner accès à votre équipe](/fr/build/first-hour/team-access/), [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-06 | Application des autorisations d’écriture | [Application des autorisations](/fr/admin/under-the-hood/how-access-is-enforced/), [Sécurité et gouvernance](/fr/discover/security/), [Syntaxe des lignes de permission](/fr/reference/permission-syntax/) |
| RBC-07 | Garde-fou sur l’autorité des rôles | [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/), [Rôles, niveaux et garde-fou](/fr/admin/people/who-can-change-roles/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-08 | Grants d’app | [Ce que les apps peuvent atteindre](/fr/admin/apps-access/app-grants/), [Apps : grants ∩ rôles](/fr/build/apps/connect/what-an-app-can-do/), [Comment fonctionnent les apps sur Facet](/fr/build/apps/how-apps-work/), [Apps rapides à créer et à remplacer](/fr/discover/how-it-works/apps/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-09 | Garde-fou sur les métadonnées | [Application des autorisations](/fr/admin/under-the-hood/how-access-is-enforced/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-10 | Contextes d’authentification | [Assistant et permissions](/fr/admin/under-the-hood/ai-and-permissions/), [Pourquoi un seul rôle à la fois](/fr/admin/under-the-hood/one-role-at-a-time/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-11 | Manifeste de permissions | [Adapter l’interface au manifeste](/fr/build/apps/connect/permission-manifest/), [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-12 | Canaux de connectivité des rôles | [Sécurité et gouvernance](/fr/discover/security/) |
| RBC-13 | Modèles de rôles et composition | [Composer ses rôles avec des modèles](/fr/admin/people/role-templates/), [Sécurité et gouvernance](/fr/discover/security/) |

## PKG — paquets de la place de marché

| ID | Fonctionnalité | Pages |
| --- | --- | --- |
| PKG-01 | Format et manifeste des paquets | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-02 | Installation de paquets | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-03 | Mise à niveau des paquets et dérive | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-04 | Désinstallation de paquets | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-05 | Signature des paquets et confiance | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-06 | Registre et catalogue de paquets | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-07 | Commandes CLI de paquets | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-08 | Interface de la place de marché | [Installer des paquets](/fr/admin/apps-access/packages/) |
| PKG-09 | Enregistrement d’un paquet installé | [Installer des paquets](/fr/admin/apps-access/packages/) |

## Voir aussi

- [Pour commencer](/fr/discover/)
- [Construire des domaines](/fr/build/)
- [Gouverner l’accès](/fr/admin/)
- [Construire des apps](/fr/build/apps/)
- [Opérer](/fr/admin/)
