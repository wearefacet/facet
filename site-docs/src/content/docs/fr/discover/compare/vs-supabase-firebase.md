---
type: explanation
title: Facet vs Supabase et Firebase
description: Supabase et Firebase donnent des briques ; Facet livre un socle gouverné (permissions, audit, espace de travail, apps hébergées) pour le métier, sans plomberie.
audience: [evaluator, developer]
features: []
sidebar:
  order: 5
verified_at: bd4be053
---

**En résumé :** Supabase et Firebase fournissent les briques à vos développeurs. Facet fournit le socle gouverné déjà assemblé ; votre équipe consacre son temps au métier, pas à la plomberie.

## À qui s’adresse cette page

Vous choisissez le socle d’un outil interne ou d’un petit produit. Vos développeurs, ou les outils IA qui les suppléent, mentionnent Supabase ou Firebase. Vous voulez savoir ce que chaque plateforme fournit dès l’installation et ce que vous devrez encore concevoir, construire et maintenir vous-même.

## La différence fondamentale

Supabase et Firebase sont des backends pour développeurs : base de données, authentification, stockage de fichiers, fonctions serveur et synchronisation en temps réel. Les deux sont matures, avec de grandes communautés, et excellent dans leur domaine. Facet ne cherche pas à être un meilleur backend. Il adopte une autre position. Un outil métier interne a surtout besoin de rôles, de permissions par enregistrement, d’un historique des changements, d’une interface d’administration et de l’hébergement des apps. Facet fournit ces éléments avec des paramètres gouvernés par défaut. Personne ne les conçoit donc à partir de zéro pour chaque projet.

Un backend vous donne la liberté de tout construire et l’obligation de tout construire. La différence apparaît dans le travail que chaque configuration vous laisse :

- **Permissions.** Dans Supabase, vous écrivez des politiques de sécurité au niveau des lignes (RLS) en SQL. Dans Firebase, vous écrivez des règles de sécurité dans un langage dédié. La configuration sûre n’est pas toujours celle appliquée par défaut. Supabase active RLS par défaut pour les tables créées dans son éditeur de tableau de bord. Ce n’est pas le cas pour une table créée dans l’éditeur SQL, par un outil de migration ou par l’API, comme le font les agents de code IA. Vous devez alors activer RLS vous-même. Depuis le 30 mai 2026, les nouveaux projets excluent aussi leur schéma public de la Data API par défaut. Sans privilège SQL explicite (`GRANT`), l’API ne voit pas la table, quel que soit son mode de création. Supabase a répondu par des avertissements, des alertes et un conseiller de sécurité. Il décrit la sécurité comme une responsabilité partagée. Une analyse d’UpGuard en octobre 2026 a néanmoins trouvé 16 326 bases de données Supabase avec des tables lisibles par tous. Dans Facet, les rôles, périmètres de lignes et étiquettes de champs sont vérifiés sur chaque chemin d’accès. Il n’y a pas d’état « désactivé » à oublier.
- **Audit.** Un backend n’a pas d’historique des enregistrements tant que personne n’en construit un. Facet enregistre chaque changement (qui, quoi, quand) par défaut, avec possibilité de retour arrière pour chaque document.
- **Interface d’administration.** Supabase et Firebase fournissent des consoles pour développeurs. Les personnes qui travaillent chaque jour avec les données ont besoin de vues et de formulaires d’édition ; l’espace de travail de Facet les fournit, générées à partir de modèles de vue écrits par l’assistant.
- **Hébergement et déploiement des apps.** Dans une configuration Supabase, vous hébergez et déployez le frontend vous-même. Facet héberge les fichiers de vos apps et permet à leurs utilisateurs de se connecter par OAuth. L’auteur d’une app peut la publier et effectuer un retour arrière pour restaurer une version antérieure, sans pipeline.

Firebase ajoute deux points de vigilance spécifiques. Il fonctionne uniquement sur Google Cloud, sans version pour vos propres serveurs. La facturation Blaze est par opération (lectures, écritures, invocations de fonctions), avec des alertes budgétaires qui vous informent sans arrêter l’utilisation. Une analyse à l’échelle d’Internet en 2024 a trouvé 916 sites Firebase mal configurés exposant environ 19,9 million de mots de passe en clair. La leçon rejoint celle de Supabase : la plateforme fournit les outils et la configuration sûre vous incombe.

Pour être équitable envers ces deux plateformes : Supabase est open source, gratuit à auto-héberger et repose sur une base PostgreSQL standard que vous pouvez exporter. Lorsque vous avez besoin d’une logique serveur arbitraire, d’une app grand public ou des SDK mobiles de Firebase avec synchronisation hors ligne, ces plateformes sont le bon outil. Facet n’est pas un backend d’applications complet.

## Comparaison détaillée

| Dimension | Supabase et Firebase | Facet |
| --- | --- | --- |
| Objectif principal | Backends pour développeurs : base de données, authentification, stockage, fonctions, temps réel | Espace central gouverné pour les données métier d’une organisation, avec les apps qui les exploitent |
| Qui construit | Des développeurs, à chaque couche | Des personnes métier avec l’assistant ; des développeurs avec le SDK et MCP |
| Délai pour obtenir un outil gouverné | Semaines de travail backend : schéma, politiques, audit, écrans d’administration, hébergement | La gouvernance existe dès le premier jour ; vous modélisez le domaine et construisez les écrans |
| Propriété et portabilité des données | Supabase : PostgreSQL standard, auto-hébergeable, exportable. Firebase : modèle de données et API propriétaires, pas d’auto-hébergement | Votre propre PostgreSQL ; export/import de domaine, API, webhooks |
| Hébergement et résidence des données | Supabase dans le cloud ou auto-hébergé (gratuit, via Docker ou CLI) ; Firebase sur Google Cloud seulement | Auto-hébergement où vous voulez |
| Permissions | Vous les concevez et les maintenez : politiques RLS en SQL (Supabase), règles de sécurité (Firebase). RLS n’est pas activé par défaut pour les tables créées hors de l’éditeur de tableau de bord ; depuis mai 2026, les nouveaux projets gardent aussi les tables hors de la Data API tant que vous n’accordez pas l’accès | Des rôles avec périmètres de lignes et étiquettes de champs ; Facet les vérifie sur chaque chemin d’accès. Activés par défaut pour chaque enregistrement |
| Audit et historique | Journaux d’audit de l’authentification (Supabase, 24 heures à 28 jours selon l’offre) ; l’historique des enregistrements est à construire | Journal complet des changements par enregistrement par défaut : qui, quoi, quand ; retour arrière possible pour chaque document. Rétention fixée par vous, globalement ou par doctype |
| Interface d’administration | Consoles pour développeurs | Espace de travail pour les utilisateurs quotidiens : vues liste, calendrier et kanban, plus une page d’édition par document |
| Stockage de fichiers | Supabase Storage avec ses propres politiques d’accès ; Firebase Cloud Storage avec ses propres règles | Intégré, sur un stockage compatible S3, sous les mêmes grants que les enregistrements. Volume limité uniquement par votre stockage |
| Apps personnalisées en complément | Vous hébergez et déployez le frontend ; Firebase Hosting pour les apps Firebase | Apps sur le SDK, avec connexion OAuth et tokens liés à la clé propre de l’app. Facet les héberge ; leur auteur peut les publier et effectuer un retour arrière pour restaurer une version antérieure |
| IA | Outillage IA côté développeurs ; l’IA de votre app pour vos utilisateurs reste à intégrer (fonctions IA de Supabase, Firebase AI Logic) | Assistant intégré et builder sur votre propre clé d’API, tout fournisseur ; assistant intégrable à vos apps en un appel ; MCP pour les agents de code avec un rôle fixe que vous choisissez. Chaque IA agit dans les limites du rôle de l’utilisateur |
| Logique et automatisation | Edge Functions (Supabase), Cloud Functions (Firebase) : code serveur arbitraire | Hooks de cycle de vie Lua sur les événements de documents dans un domaine ; mises à jour en temps réel ; webhooks pour piloter des outils d’automatisation externes |
| Rapports et analytique | Rien d’intégré (SQL et les consoles) | Aucun graphique intégré ; un outil de BI lit les données par export ou par l’API, donc les règles de rôles s’appliquent toujours. L’accès direct à la base est un privilège d’administration, hors du modèle de rôles |
| Modules métier prêts à l’emploi | Aucun | Aucun module préconstruit ; l’assistant modélise votre domaine avec vous |
| Modèle tarifaire | Supabase : offre gratuite, Pro à partir de $25 par mois plus l’utilisation. Firebase : offre Spark gratuite, Blaze au paiement à l’usage, facturé par opération. Le temps de développement nécessaire pour construire la gouvernance s’y ajoute | Gratuit à utiliser et à auto-héberger (code source disponible, BSL 1.1), quel que soit le nombre d’utilisateurs ; services payants seulement si vous le souhaitez |
| Maturité | Grandes communautés, outillage mature, années de présence sur le marché | Jeune produit en bêta, petit écosystème, fondé sur des technologies éprouvées : PostgreSQL, Redis, un journal d’événements |

## Quand choisir Supabase ou Firebase

Ces plateformes sont particulièrement adaptées lorsque quatre conditions sont réunies. Votre équipe de développement sait exactement ce qu’elle veut construire. Les flux de données sont intenses. Vous avez besoin d’un contrôle profond sur le stockage des données, pour des raisons de performance ou d’architecture. Vous avez le temps de tout implémenter et de tout maintenir vous-même. En particulier :

- **Vos développeurs veulent le contrôle total** : SQL, fonctions, files d’attente, index personnalisés, sans limite.
- **Le produit est grand public.** Inscriptions grand public, apps mobiles à grande échelle, notifications push, synchronisation hors ligne : Firebase est notamment conçu pour cela, pas Facet. Les comptes Facet viennent d’invitations et du SSO, sans inscription publique en libre-service.
- **Vous avez besoin aujourd’hui d’une logique serveur arbitraire.** La logique de Facet s’exécute dans des hooks Lua à l’intérieur d’un domaine ; au-delà, utilisez un outil d’automatisation comme n8n ou vos propres services.
- **Vous voulez l’écosystème** : bibliothèques, guides et vivier de recrutement construits autour de ces plateformes en dix ans.
- **Supabase précisément :** vous voulez un backend open source sur PostgreSQL standard, auto-hébergé ou dans le cloud, et vous prendrez en charge sa configuration de sécurité.

## Quand choisir Facet

- **L’outil sert votre propre personnel** et les enregistrements (clients, machines, dossiers, contrats) doivent survivre, quelle que soit l’app qui les modifie.
- **Il n’y a pas de développeur backend** et l’alternative est une app générée par l’IA qui décide de ses propres permissions. Dans Facet, l’app reçoit un token dont les droits ne dépassent jamais ceux autorisés par le rôle de l’utilisateur ni par le grant de l’app ; la couche de données vérifie les règles quel que soit le code de l’app.
- **Vous avez des développeurs, mais leur temps est plus utile au métier** qu’à reconstruire l’authentification, les permissions, l’audit, les écrans d’administration et l’hébergement pour chaque outil.
- **Quelqu’un demandera qui a changé quoi.** L’historique existe dès le premier enregistrement, avec retour arrière ; il n’est pas ajouté après le premier incident.
- **L’équipe a besoin d’une interface fonctionnelle dès le premier jour.** Les vues et pages d’édition de l’espace de travail sont fournies avec le produit, et non réalisées pendant le sprint d’un développeur.
- **Les personnes qui construisent une app doivent pouvoir la livrer**, sans compte d’hébergement ni pipeline de déploiement.
- **Vous voulez les données et la possibilité d’exploiter toute la pile sur votre propre infrastructure**, sans licence par utilisateur ni facturation par opération.
- **Vous voulez un espace central gouverné qui s’étend domaine par domaine**, où chaque nouvel outil réutilise les comptes, rôles, historique et hébergement du précédent.

## Utiliser les deux

La séparation est nette, car les besoins diffèrent :

- **Gardez Supabase ou Firebase pour le produit grand public ou mobile**, si vous en avez un.
- **Placez les enregistrements internes gouvernés dans Facet** : clients, opérations et fichiers associés, avec leurs permissions.
- **Connectez-les** par l’API, des webhooks ou des exports. Un webhook Facet peut déclencher vos fonctions Supabase.
- **Industrialisez les prototypes.** Si un prototype Supabase doit gérer de vraies données internes, déplacez la couche de données vers Facet et dirigez le frontend vers le SDK. La connexion, les permissions, l’historique et l’hébergement sont fournis avec Facet.

## Ce que Facet ne fait pas encore

Nous préférons vous le dire nous-mêmes :

- **Facet n’est pas un backend d’applications complet.** Une logique serveur arbitraire nécessite toujours vos propres services ; la logique de Facet est du Lua dans un seul domaine.
- **Il n’y a pas de moteur de workflows inter-domaines.** Les workflows inter-domaines et les chaînes de validation s’exécutent dans un outil d’automatisation comme n8n, piloté par les webhooks ou l’API de Facet.
- **Facet sert une seule organisation.** Il n’y a pas d’inscription publique en libre-service ; un produit B2C est donc peu adapté.
- **Facet est en bêta.** Les écosystèmes, la documentation et les communautés de Supabase et Firebase sont beaucoup plus vastes aujourd’hui.

## Questions fréquentes

**Nous avons des développeurs. Pourquoi choisir Facet ?**
Pour la même raison que vous utilisez un framework plutôt que des sockets bruts : les bons paramètres par défaut. Facet fournit l’identité, les permissions, l’audit, les fichiers et l’hébergement des apps, vérifiés dans la couche de données ; vos développeurs consacrent leur temps à ce qui est propre à votre métier. Si votre équipe sait exactement ce dont elle a besoin, gère des flux de données intenses, exige un contrôle de bas niveau sur le stockage et a le temps de construire et maintenir le reste, Supabase convient très bien.

**Facet remplace-t-il Supabase ?**
Non. Supabase est un backend pour les apps que vous développez ; Facet est un espace central gouverné pour les données métier, avec des apps qui s’appuient dessus. Les deux coexistent bien : produit grand public sur Supabase, enregistrements internes dans Facet, connectés par l’API.

**Puis-je quitter Facet avec mes données ?**
Oui. Les données de Facet sont stockées dans votre PostgreSQL, exportables par l’API et les exports de domaines ; vous pouvez exploiter toute la pile vous-même. Sur Firebase, le modèle de données et les API sont propriétaires ; partir implique de réécrire la couche de données.

**Firebase est gratuit au départ. Et Facet ?**
Facet est gratuit à utiliser et à auto-héberger, à toute échelle ; vous payez vos serveurs. L’offre gratuite de Firebase est généreuse, mais l’offre Blaze facture par opération ; une requête inefficace entraîne des factures récurrentes sans plafond de dépense strict.

**Quelle plateforme est la plus sûre ?**
Ce n’est pas la bonne question : les trois fournissent les outils. La vraie question est de savoir ce qui arrive quand personne ne les configure correctement ; les analyses ci-dessus montrent la réponse à grande échelle. Le choix de Facet est de faire des permissions et de l’audit le socle, pas une tâche de configuration.

## Voir aussi

- [Comparer](/fr/discover/compare/) : toutes les pages de comparaison.
- [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/) : les erreurs de configuration Supabase dans le contexte des apps construites par l’IA.
- [Sécurité et gouvernance](/fr/discover/security/)
- [Rôles et lignes de permission](/fr/admin/people/roles-and-permissions/)
- [Facet est-il fait pour vous ?](/fr/discover/is-it-right-for-you/) : y compris les charges de travail qui exigent un contrôle de plus bas niveau.

## Sources

- Supabase, tarifs : Free, Pro à partir de $25 par mois plus l’utilisation, Team $599 par mois ; auto-hébergement gratuit via Docker ou CLI ; fenêtres du journal d’audit de l’authentification selon l’offre ; SOC 2 et ISO 27001 à partir de Team — https://supabase.com/pricing — vérifié le 2026-11-13
- UpGuard, « Everything Everywhere : Systemic Data Exposure in Supabase Apps » (octobre 2026) : 16 326 bases avec des tables lisibles sur environ 300 000 domaines ; RLS par défaut seulement pour les tables créées dans l’éditeur de tableau de bord, pas par l’API — https://www.upguard.com/blog/everything-everywhere-systemic-data-exposure-in-supabase-apps — vérifié le 2026-11-13
- Supabase, rétrospective sécurité 2025 : valeurs par défaut de RLS, avertissements et Security Advisor ; sécurité décrite comme une responsabilité partagée — https://supabase.com/blog/supabase-security-2025-retro — vérifié le 2026-11-13
- Supabase, « Securing your API » (docs) : RLS activé par défaut pour les tables créées dans le tableau de bord, à activer vous-même pour l’éditeur SQL et les autres outils ; une table reste hors de la Data API tant qu’un rôle n’a pas reçu de privilèges sur elle ; la valeur par défaut de la plateforme évolue vers une exposition sur autorisation explicite pour les nouveaux objets — https://supabase.com/docs/guides/api/securing-your-api — vérifié le 2026-11-20
- Open Source Alternatives, sur Supabase comme solution open source et auto-hébergeable sur PostgreSQL standard — https://www.opensourcealternatives.to/blog/supabase-vs-firebase — vérifié le 2026-11-13 (l’affirmation sur l’auto-hébergement figure aussi sur https://supabase.com/pricing)
- Firebase, tarifs : Spark (sans frais) et Blaze (paiement à l’usage, facturé par opération : lectures de documents, écritures, invocations de fonctions, egress) — https://firebase.google.com/pricing — vérifié le 2026-11-13
- Appwrite (un concurrent de Firebase, à prendre comme contexte), sur l’absence d’auto-hébergement de Firebase et le coût d’une migration — https://appwrite.io/blog/post/firebase-vs-open-source-tradeoffs — vérifié le 2026-11-13
- Verdent, sur les alertes budgétaires de Firebase qui n’arrêtent pas l’utilisation — https://www.verdent.ai/guides/devtools/firebase-pricing — vérifié le 2026-11-13
- Malwarebytes, sur l’analyse de 2024 : 916 sites Firebase mal configurés et 19,9 million de mots de passe en clair — https://www.malwarebytes.com/pt/blog/personal/2024/03/19-million-plaintext-passwords-exposed-by-incorrectly-configured-firebase-instances — vérifié le 2026-11-13
- Les affirmations sur Facet viennent de ce site : [Facet est-il fait pour vous ?](/fr/discover/is-it-right-for-you/) et [Sécurité et gouvernance](/fr/discover/security/).
