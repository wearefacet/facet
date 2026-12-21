---
title: Outils d’agent
description: Chaque outil d’agent avec sa description et ses paramètres.
audience: [developer, operator]
features: [AI-04]
type: reference
sidebar:
  order: 13
verified_at: 008dd880
---

> Généré depuis `src/agent_tools/` par `make gen-docs-agent-tools`. Ne modifiez pas ce fichier à la main.

Vous écrivez ou testez un client d’agent et vous avez besoin de l’ensemble exact des outils, de la classe d’accès de chaque outil et du schéma de chaque paramètre. La table liste tous les outils du registre et renvoie à [Outils d’agent sur Facet](/fr/build/apps/agents/agent-tools/) pour les concepts. Les tables sont générées depuis le code source : elles restent donc synchronisées avec le code.

Facet expose un catalogue unique d’outils de documents à toutes les surfaces d’agent. Le serveur de ressources MCP liste tout le catalogue sous `tools/list` ; les assistants embarqués montent le sous-ensemble dont ils ont besoin. Le registre contient 23 outils. La visibilité filtre la liste par rôle ; le contrôle s’exécute toujours à l’appel, exactement comme en REST.

La colonne Accès reprend la balise `requires` de l’outil dans le registre. Un rôle voit un outil quand ses permissions couvrent cette classe :
- **`read`** — au moins une ligne de lecture.
- **`write`** — au moins une ligne `create`, `update` ou `delete`.
- **`action`** — une action nommée ou le joker `*`.
- **`none`** — toujours visible pour un principal connecté.

| Outil | Accès | Objectif | Paramètres |
|---|---|---|---|
| `aggregate_documents` | read | Agrège les documents d’un doctype avec la même grammaire de filtres que `list_documents`. | aggregate (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>field (string, facultatif)<br>filters (object, facultatif)<br>parent_id (string, facultatif)<br>scope (string, facultatif) |
| `batch` | write | Applique une liste ordonnée d’écritures de façon atomique — tout aboutit ou rien n’aboutit. | ops (array, obligatoire) |
| `call_action` | action | Exécute une action nommée sur un document. | action (string, obligatoire)<br>args (object, facultatif)<br>doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire) |
| `create_document` | write | Crée un document du doctype donné. | content (object, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>parent_id (string, facultatif) |
| `create_sidecar` | write | Crée un enregistrement sidecar rattaché à un document hôte — la création de sidecars imbriqués dans le périmètre du hôte (REST : POST /Api/:domain/:doctype/:id/:segment), valable pour tous les doctypes sidecar (comments, attachments, ...). | content (object, obligatoire)<br>doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>segment (string, obligatoire) |
| `delete_document` | write | Supprime logiquement un document (tombstone, récupérable par rejeu d’audit). | doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire) |
| `get_artifact` | read | Génère une URL de téléchargement signée à courte durée de vie pour un artefact. | artifact_id (string, obligatoire) |
| `get_backrefs` | read | Trouve les documents non supprimés qui pointent vers un document — l’inverse de `get_links`. | cursor (string, facultatif)<br>doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire) |
| `get_document` | read | Lit un document par son ID stocké — le `meta.id` porté par une ligne de liste (un ID court est refusé ; l’ID complet doit être fourni). | doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>expand (array, facultatif)<br>fields (array, facultatif) |
| `get_links` | read | Obtient les liens sortants d’un document — les références `urn:facet:…` vers lesquelles ce document pointe (depuis ses champs de référence et ses liens `longtext` intégrés au texte). | doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire) |
| `get_schema` | read | Obtient le schéma complet d’un doctype : champs (types, `required`, contraintes), actions nommées avec leurs arguments typés, doctypes enfants, doctype parent (`member_of`, sur un enfant), segments sidecar (types d’enregistrements limités au hôte et rattachés par les routes imbriquées — par exemple comments ou attachments, via `create_sidecar/list_sidecars`), et périmètres nommés. | doctype (string, obligatoire)<br>domain (string, obligatoire) |
| `list_artifact_refs` | read | Liste les documents non supprimés qui référencent actuellement un artefact — à la fois dans les emplacements de champ `file` et dans les liens `urn:facet:artifact:<id>` intégrés aux champs `longtext`. | artifact_id (string, obligatoire)<br>cursor (string, facultatif) |
| `list_doctypes` | read | Liste les doctypes d’un domaine. | cursor (string, facultatif)<br>domain (string, obligatoire)<br>limit (integer, facultatif) |
| `list_documents` | read | Liste les documents d’un doctype. | cursor (string, facultatif)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>expand (array, facultatif)<br>fields (array, facultatif)<br>filters (object, facultatif)<br>items (integer, facultatif)<br>page (integer, facultatif)<br>parent_id (string, facultatif)<br>scope (string, facultatif)<br>sort (array, facultatif) |
| `list_domains` | read | Liste les domaines réels (contextes bornés) disponibles dans Facet. | cursor (string, facultatif)<br>limit (integer, facultatif) |
| `list_mutations` | read | Liste l’historique des mutations d’un document ou, sans `doc_id`, les mutations récentes de tout l’espace de travail (`domain`/`doctype` servent de filtres ; nécessite un grant de lecture avec joker). | doc_id (string, facultatif)<br>doctype (string, facultatif)<br>domain (string, facultatif)<br>filters (object, facultatif)<br>items (integer, facultatif)<br>page (integer, facultatif)<br>sort (array, facultatif) |
| `list_sidecars` | read | Liste les enregistrements sidecar d’un segment rattachés à un document hôte — la liste de sidecars imbriqués dans le périmètre du hôte (REST : GET /Api/:domain/:doctype/:id/:segment), valable pour tous les doctypes sidecar. | doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>items (integer, facultatif)<br>page (integer, facultatif)<br>segment (string, obligatoire) |
| `ping` | none | Sonde de santé. | — |
| `request_artifact_upload` | write | Obtient une URL de téléversement signée à usage unique pour l’artefact d’un fichier. | filename (string, obligatoire)<br>size_bytes (integer, facultatif) |
| `resolve_refs` | read | Résout en un seul appel un lot d’URN de documents (`urn:facet:domain.Doctype.id` — les liens intégrés des champs `longtext`, les entrées `links` ou les valeurs de référence) en documents. | fields (array, facultatif)<br>refs (array, obligatoire) |
| `search_documents` | read | Recherche dans tous les doctypes lisibles à la fois — utilisez-le quand vous ne savez pas où se trouve un document. | cursor (string, facultatif)<br>domain (string, facultatif)<br>items (integer, facultatif)<br>query (string, obligatoire) |
| `update_document` | write | Met à jour partiellement un document. | doc_id (string, obligatoire)<br>doctype (string, obligatoire)<br>domain (string, obligatoire)<br>patch (object, obligatoire) |
| `whoami` | none | Ne prend aucun argument — appelez-le avec un objet vide. | — |

Un seul outil ne figure pas dans le registre : `read_skill`, le chargeur de compétences. La surface MCP l’ajoute à `tools/list`, et l’assistant d’espace de travail monte le sien. Tous deux prennent un argument obligatoire, `name` (string). Cet outil donne accès au corpus de compétences partagé de `src/agent_tools/skills/`, filtré par le front-matter `surfaces` de chaque fichier de compétence.

## Voir aussi

- [Ce que les agents peuvent faire](/fr/build/apps/agents/agent-tools/)
- [Connecter des agents par MCP](/fr/build/apps/agents/mcp/)