---
type: explanation
title: Facet vs Retool et les outils low-code
description: "Retool crée des écrans sur vos bases ; Facet gouverne les données : espace de travail, apps hébergées et règles par enregistrement, sans licence par personne."
audience: [evaluator]
features: []
sidebar:
  order: 4
verified_at: bd4be053
---

**En résumé :** Retool construit des écrans au-dessus de vos données. Facet *est* la couche de données, avec les règles, l’historique et l’hébergement des apps intégrés.

## À qui s’adresse cette page

Votre équipe a besoin de panneaux d’administration et d’outils internes. Un développeur a proposé Retool ; une autre personne demande si les données doivent d’abord être mises en ordre. Cette page sépare les deux besoins et vous aide à identifier celui que vous avez réellement.

## La différence fondamentale

Retool est une couche UI (interface utilisateur) mature. Vous connectez vos bases de données et vos API ; son builder visuel les transforme en panneaux d’administration, tableaux de bord et apps internes. Sa page tarifaire décrit clairement le modèle : vos requêtes s’exécutent sur vos propres sources de données et Retool ne stocke pas vos données. Retool propose aussi une base PostgreSQL hébergée et un moteur de workflows, mais le produit central reste la couche d’écrans.

Ce modèle suppose une base existante avec un schéma clair, des sauvegardes et un responsable identifié. Beaucoup d’entreprises de 20 à 200 personnes n’en ont pas. Leurs enregistrements sont dans des tableurs et la question de « l’outil interne » est en réalité une question de données.

Facet répond à ce besoin. Il stocke les données dans PostgreSQL, vérifie qui peut lire et modifier chaque enregistrement, conserve l’historique, stocke les fichiers et héberge les apps de votre équipe. Il fournit aussi un espace de travail avec vues liste, calendrier et kanban, ainsi qu’une page d’édition par document, générées à partir de modèles de vue écrits par l’assistant. Beaucoup de domaines n’ont besoin d’aucun écran personnalisé.

### L’IA a modifié les coûts de construction

Le builder de Retool est désormais assisté par l’IA : décrivez l’app et il génère un point de départ au format Retool. Avec Facet, tout outil de programmation IA construit l’app en JavaScript standard sur le SDK Facet ; son auteur la publie directement sur Facet, sans serveur ni pipeline. Lorsque la construction des écrans ne prend qu’un après-midi, le builder perd l’essentiel de sa valeur. Vous conservez les données sous-jacentes et les règles qui les protègent.

### Qui protège les enregistrements ?

Les journaux d’audit de Retool (offre Business et supérieures) enregistrent les requêtes exécutées et les actions réalisées *dans Retool*. L’historique des enregistrements eux-mêmes (qui a modifié ce client, quand, et quel était son état précédent) relève de votre base. Les règles par enregistrement aussi : si deux apps Retool interrogent la même table, chacune doit les appliquer correctement.

Dans Facet, ces deux éléments résident dans la couche de données. Chaque accès (espace de travail, API, vos apps, assistant IA, app Retool qui appelle l’API) passe par le même contrôle de permission et est enregistré dans le même historique.

## Comparaison détaillée

| Dimension | Retool et les outils low-code | Facet |
| --- | --- | --- |
| Objectif principal | Builder visuel d’outils internes au-dessus de vos bases et API ; aussi base PostgreSQL hébergée et workflows | Espace central gouverné pour vos données métier, avec les apps qui les exploitent |
| Qui construit | Développeurs et analystes dans un builder visuel, sur des sièges builder payants ; un builder IA assiste sur chaque offre | Personnes métier avec l’assistant de création de domaines ; apps avec tout outil de programmation IA ou le SDK. Aucun siège builder |
| Propriété et portabilité des données | Vos bases et API conservent les données ; Retool les interroge. Les apps sont stockées au format Retool | Votre propre PostgreSQL ; export/import de domaine, API, webhooks. Les apps sont du JavaScript standard que vous conservez |
| Hébergement et résidence des données | Retool Cloud ; déploiements auto-hébergés et air-gapped sur l’offre Enterprise | Auto-hébergement où vous voulez, sur toute offre |
| Déploiement d’une app | Publication dans Retool | Son auteur la téléverse dans Facet ; toute version antérieure peut être restaurée |
| Permissions | Permissions étendues à partir de l’offre Business ; rôles granulaires sur Enterprise. Les règles par enregistrement sont dans les requêtes de chaque app ou dans votre base | Des rôles avec périmètres de lignes et étiquettes de champs ; Facet les vérifie sur chaque chemin d’accès. Inclus, sans niveau d’offre supplémentaire |
| Audit et historique | Journaux d’audit à partir de l’offre Business : activité de Retool, pas historique de vos enregistrements | Journal complet des changements par enregistrement par défaut : qui, quoi, quand ; retour arrière possible pour chaque document. Rétention fixée par vous, globalement ou par doctype |
| Stockage de fichiers | Via les services de stockage connectés que vous configurez | Intégré, sur un stockage compatible S3, sous les mêmes grants que les enregistrements. Volume limité uniquement par votre stockage |
| IA | Builder d’apps IA sur toutes les offres ; crédits IA mutualisés ; votre propre clé de fournisseur sur Enterprise seulement | Assistant intégré et builder sur votre propre clé d’API, tout fournisseur, dès le premier jour ; assistant intégrable à vos apps ; MCP pour les agents de code. Chaque IA agit dans les limites du rôle de l’utilisateur |
| Logique et automatisation | Workflows avec quotas d’exécution mensuels, planifications et déclencheurs webhook | Hooks de cycle de vie Lua sur les événements de documents dans un domaine ; mises à jour en temps réel ; webhooks pour piloter des outils d’automatisation externes |
| Rapports et analytique | Tableaux de bord que vous construisez | Aucun graphique intégré ; un outil de BI lit les données par export ou par l’API, donc les règles de rôles s’appliquent toujours. L’accès direct à la base est un privilège d’administration, hors du modèle de rôles |
| Modules métier prêts à l’emploi | Non ; une galerie de modèles | Aucun module préconstruit ; l’assistant modélise votre domaine avec vous |
| Modèle tarifaire | Par builder et par mois, plus un tarif par utilisateur interne ; utilisateurs externes facturés séparément | Gratuit à utiliser et à auto-héberger (code source disponible, BSL 1.1), quel que soit le nombre d’utilisateurs ; services payants seulement si vous le souhaitez |
| Maturité | Plateforme mature, large base de clients et bibliothèque de connecteurs | Jeune produit en bêta, petit écosystème, fondé sur des technologies éprouvées : PostgreSQL, Redis, un journal d’événements |

## Quand choisir Retool

- Vous exploitez déjà PostgreSQL, MySQL, MongoDB ou un ensemble d’API, et ils fonctionnent. Vous avez besoin de panneaux d’administration ce trimestre, pas d’une nouvelle plateforme de données.
- Vous avez des développeurs qui veulent un contrôle au niveau des composants, du JavaScript personnalisé et du SQL direct.
- Vous avez besoin aujourd’hui de nombreux connecteurs tiers (Stripe, Salesforce, API REST internes) issus d’une bibliothèque mature.
- Vous voulez des workflows et des automatisations planifiées dans le même outil.
- Votre équipe préfère un builder visuel au code écrit par l’IA.

## Quand choisir Facet

- **Il n’existe pas encore de magasin de données gouverné.** Les enregistrements sont dans des tableurs et personne n’est responsable du schéma, des sauvegardes ou des règles par ligne. Un builder d’écrans ne corrige pas ce problème ; une couche de données le peut.
- **Beaucoup de personnes utiliseront les outils.** La tarification par utilisateur grandit avec chaque collègue qui ouvre une app. Facet n’a pas de licence par utilisateur.
- **L’historique des enregistrements doit être prouvable** : qui a changé quoi, avec retour arrière, vérifié dans la couche de données plutôt que reconstitué depuis le journal d’activité d’un outil.
- **Les données doivent rester sur votre infrastructure** et l’auto-hébergement ne doit pas exiger un contrat Enterprise.
- **Les personnes qui ont besoin des outils doivent pouvoir les construire et les livrer**, avec un outil IA, sans siège développeur ni pipeline de déploiement.
- **D’autres outils suivront.** Chaque nouvelle app s’appuie sur le même magasin de données gouverné, avec la même connexion, les mêmes rôles et le même audit ; le deuxième outil coûte donc moins cher que le premier.

## Utiliser les deux

Les outils peuvent coopérer : Retool se connecte à des API et Facet expose une API HTTP.

- **Une app Retool peut lire et écrire dans Facet par l’API.** Chaque appel passe les contrôles de permission de Facet et alimente son historique ; les règles par enregistrement sont donc respectées, quel que soit l’outil à l’origine de la requête. Voir [Utiliser l’API REST](/fr/build/apps/data/rest-api/).
- **Gardez Retool pour les écrans que vos développeurs maintiennent déjà.** Placez les nouvelles données gouvernées dans Facet et dirigez les requêtes Retool vers son API.
- **Le flux inverse fonctionne aussi.** Les webhooks de Facet notifient les autres systèmes lorsque des enregistrements changent.

## Ce que Facet ne fait pas encore

Nous préférons vous le dire nous-mêmes :

- **L’espace de travail n’est pas un builder d’apps.** Il couvre les vues liste, calendrier, kanban et édition. Un écran adapté à un workflow précis nécessite une app personnalisée, construite avec un outil IA ou avec du code.
- **Il n’y a pas de builder visuel.** Les apps personnalisées sont écrites par un outil IA ou un développeur. Si votre équipe ne fait appel ni à l’un ni à l’autre, elle dispose de l’espace de travail.
- **Il n’y a pas de moteur de workflows inter-domaines.** Les hooks Lua s’exécutent dans un seul domaine. Les workflows qui traversent plusieurs domaines, ou les chaînes de validation, s’exécutent dans un outil d’automatisation comme n8n, piloté par les webhooks ou l’API de Facet.
- **Facet est en bêta.** La bibliothèque de connecteurs, l’ensemble de composants et la communauté de Retool sont beaucoup plus vastes aujourd’hui.

## Questions fréquentes

**Nous avons déjà PostgreSQL. Facet remplace-t-il Retool ?**
Non, ce sont des couches différentes. Retool construit des écrans au-dessus de votre base existante ; Facet stocke les données avec permissions, historique, fichiers et hébergement. Si votre base fonctionne, si vos développeurs en sont responsables et si les règles par enregistrement sont déjà traitées, Retool au-dessus de cette base est un choix solide. S’il manque l’un de ces points, commencez par les données.

**Facet peut-il se connecter à nos bases existantes ?**
Non, pas comme couche de lecture en direct : Facet constitue le magasin de données, pas une vue sur une base externe. Les données entrent par import ou par l’API, puis résident dans le PostgreSQL de Facet, avec ses permissions et son historique. Pendant une transition, un script de synchronisation ou un outil d’automatisation peut alimenter Facet depuis l’ancien système.

**Qui héberge quoi dans chaque configuration ?**
Avec Retool, vous hébergez (ou louez) la base et Retool Cloud ou votre Retool auto-hébergé sert les apps. Avec Facet, un seul déploiement contient les données, les règles, les fichiers et les apps.

**La tarification par utilisateur est-elle un problème ?**
Cela dépend du nombre de personnes qui utilisent les outils. Retool facture par builder, plus un tarif par utilisateur interne. Les journaux d’audit exigent l’offre Business, affichée à $50 par builder et $15 par utilisateur interne et par mois, avec facturation annuelle. Trois builders et 60 collègues utilisant les apps coûtent environ $1,050 par mois, hors utilisateurs externes. Pour une équipe de cinq développeurs, c’est modeste ; pour une entreprise où la plupart du personnel ouvre un outil interne chaque semaine, intégrez le poste « utilisateurs » à votre calcul avant de vous engager. La licence de Facet ne coûte rien, quel que soit l’effectif ; vous payez les serveurs et votre propre usage IA.

**Où se place l’IA ?**
Les deux produits ont évolué dans cette direction. Le builder de Retool génère une app de départ dans son propre format. Avec Facet, l’assistant conçoit le domaine, tout outil IA construit l’app sur le SDK et Facet l’héberge. Voir [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/).

## Voir aussi

- [Comparer](/fr/discover/compare/) : toutes les pages de comparaison.
- [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/)
- [Facet vs Supabase et Firebase](/fr/discover/compare/vs-supabase-firebase/) : quand l’alternative est un backend plutôt qu’un builder.
- [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) : la façon dont Facet organise les données.
- [Envoyer des webhooks](/fr/build/model/automation/webhooks/) : la livraison d’événements sortants de Facet.

## Sources

- Retool, tarifs : tarification par builder et par utilisateur interne (Team $10/$5, Business $50/$15 en annuel ; Free jusqu’à 5 utilisateurs) ; journaux d’audit et permissions étendues à partir de Business ; rôles granulaires, SSO, SCIM, déploiements auto-hébergés et air-gapped sur Enterprise ; builder IA et crédits IA mutualisés sur toutes les offres ; workflows avec quotas d’exécution ; « Your queries run against your own data sources. Retool doesn’t store your data. » — https://retool.com/pricing — vérifié le 2026-11-13
- Retool, documentation : le déploiement auto-hébergé géré par Retool est réservé à Enterprise — https://docs.retool.com/self-hosted/retool-managed/concepts — vérifié le 2026-11-13
- Les affirmations sur Facet viennent de ce site : [Qu’est-ce que Facet](/fr/discover/why-facet/).
