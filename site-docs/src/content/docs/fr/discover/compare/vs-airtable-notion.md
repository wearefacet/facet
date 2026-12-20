---
type: explanation
title: Facet vs les bases Airtable et Notion
description: Airtable et Notion démarrent vite ; Facet protège vos enregistrements métier lorsque l’espace de travail ne suffit plus.
audience: [evaluator]
features: []
sidebar:
  order: 2
verified_at: bd4be053
---

**En résumé :** Airtable et Notion sont conçus pour démarrer vite et collaborer. Facet est conçu pour protéger les enregistrements métier, en prouver l’historique et les conserver, quel que soit l’outil qui les modifie ensuite.

## À qui s’adresse cette page

Vous gérez les opérations d’une entreprise de 20 à 200 personnes. Votre équipe aime l’aspect tableur, quelqu’un a proposé Airtable ou une base Notion, et les données prennent de l’importance : clients, machines, contrats, argent. Cette page montre où ces outils suffisent et où la réponse change lorsque les données doivent être gouvernées.

## La différence fondamentale

Airtable et Notion réduisent le temps entre « j’ai une idée » et « j’ai une base ». C’est leur force, et c’est souvent le bon choix. Facet est conçu pour la suite : la preuve. Qui peut voir chaque enregistrement, qui a modifié quoi, et si l’enregistrement survit à l’outil dans lequel il a été créé.

La différence apparaît dans les fonctions recherchées lorsque les données deviennent sensibles. Dans Airtable, le journal d’audit est réservé à l’offre Enterprise Scale, avec 180 jours de rétention. Dans Notion, il est réservé à l’offre Enterprise. Les deux éditeurs réservent aussi la résidence des données (l’endroit où vos données sont physiquement stockées) à leur offre supérieure : Airtable avec Enterprise Scale, Notion avec Enterprise.

Ces choix sont raisonnables pour un éditeur SaaS. Concrètement, une entreprise de 50 personnes utilise souvent une offre intermédiaire et répond aux questions d’audit avec des exports et sa mémoire. Dans Facet, la piste d’audit, les permissions par champ et le choix de l’emplacement d’hébergement ne dépendent pas d’une offre. Ils font partie du fonctionnement du produit, pour chaque utilisateur, sans frais de licence.

Notion est aussi, avant tout, un outil de documents et de wiki. Facet ne concurrence pas Notion sur ce terrain : conservez Notion pour gérer les connaissances. La comparaison ci-dessous porte sur le côté *base de données* des deux outils, utilisé pour les enregistrements opérationnels.

Un autre point à connaître : en août 2026, Bending Spoons a accepté d’acquérir Airtable ; l’opération n’était pas finalisée lors de la dernière vérification de cette page. Le propriétaire d’un produit SaaS décide de ses prix, de ses offres et de son orientation. Facet est un logiciel que vous exploitez ; ces décisions vous appartiennent.

## Comparaison détaillée

| Dimension | Airtable et Notion | Facet |
| --- | --- | --- |
| Objectif principal | Airtable : espaces de travail proches d’une app, construits sur des bases ; Notion : documents et wikis avec bases de données | Espace central gouverné pour les données métier, avec les apps qui les exploitent |
| Qui construit | Vous, utilisateur métier ; les fonctions IA vous assistent | Une personne métier avec l’assistant IA ; apps personnalisées avec des outils IA ou le SDK |
| Propriété et portabilité des données | Le cloud de l’éditeur. Airtable exporte une table CSV à la fois ; Notion exporte l’espace de travail (HTML, Markdown, CSV) | Votre propre PostgreSQL ; export/import de domaine, API, webhooks |
| Hébergement et résidence des données | Cloud uniquement. Choix de région réservé à l’offre supérieure : Airtable Enterprise Scale (US par défaut) ; Notion Enterprise (US par défaut ; UE, Tokyo, Séoul) | Auto-hébergement où vous voulez. Vous choisissez l’emplacement des données dès le premier jour, sans changement d’offre |
| Échelle | Airtable limite les enregistrements par base selon l’offre : 1 000 sur Free, 50 000 sur Team, 125 000 sur Business | Aucun plafond d’enregistrements lié à une offre ; la capacité dépend de votre serveur |
| Permissions | Rôles au niveau de l’espace de travail, de la base ou de la page. Les règles par ligne de Notion (Business et supérieures) reposent sur une personne désignée. La restriction par champ d’Airtable demande des contournements dans les offres inférieures | Des rôles avec périmètres de lignes et étiquettes de champs ; Facet les vérifie sur chaque chemin d’accès : espace de travail, API, apps et IA |
| Audit et historique | Historique des enregistrements Airtable : 2 semaines sur Free, 1 an sur Team et Business ; journal d’audit sur Enterprise Scale seulement, 180 jours. Historique des pages Notion : 7 / 30 / 90 jours selon l’offre ; journal d’audit sur Enterprise | Journal complet des changements par défaut : qui a changé quoi, et quand ; vous pouvez effectuer un retour arrière sur n’importe quel document pour revenir à un état antérieur. Vous fixez la rétention, globalement ou par doctype : tout conserver indéfiniment ou ne garder que des instantanés de l’historique ancien |
| Stockage de fichiers | Pièces jointes avec des plafonds par offre (Airtable : 1–100 Go par base ; Notion : 5 Mo par fichier sur Free, 5 Go sur les offres payantes) | Intégré, sur un stockage compatible S3, sous les mêmes grants que les enregistrements. Le volume total est limité uniquement par votre stockage ; les téléversements sont limités à 50 Mo par fichier par défaut, valeur configurable |
| Apps personnalisées en complément | Interfaces et extensions Airtable ; API et automatisations Notion | Toute app construite par votre outil IA, sur le SDK, avec connexion OAuth. Facet l’héberge : son auteur peut la publier et effectuer un retour arrière pour restaurer une version antérieure, sans serveur à exploiter |
| IA | Airtable Omni avec crédits IA mensuels par siège ; Notion AI inclus dans Business et Enterprise, essai dans les offres inférieures | Assistant intégré et builder sur votre propre clé d’API (tout fournisseur) ; assistant intégrable à vos apps ; MCP pour les agents de code. Chaque IA agit dans les limites du rôle de l’utilisateur |
| Logique et automatisation | Automatisations avec plafonds d’exécution mensuels (Airtable) ; règles d’automatisation (Notion) | Hooks de cycle de vie Lua sur les événements de documents dans un domaine ; mises à jour en temps réel ; webhooks pour piloter des outils d’automatisation externes |
| Rapports et analytique | Extensions Airtable (graphiques, tableaux croisés, Gantt) ; graphiques et tableaux de bord Notion | Aucun graphique intégré ; un outil de BI lit les données par export ou par l’API, donc les règles de rôles s’appliquent toujours. L’accès direct à la base est un privilège d’administration, hors du modèle de rôles |
| Modules métier prêts à l’emploi | De vastes bibliothèques de modèles | Aucun module préconstruit ; l’assistant modélise votre domaine avec vous |
| Modèle tarifaire | Par siège : chaque éditeur et chaque membre est facturé, les lecteurs sont gratuits ; crédits IA en supplément | Gratuit à utiliser et à auto-héberger (code source disponible, BSL 1.1), quel que soit le nombre d’utilisateurs ; services payants seulement si vous le souhaitez |
| Maturité | Airtable depuis 2012, vaste écosystème ; Notion très largement adopté | Jeune produit en bêta, petit écosystème, fondé sur des technologies éprouvées : PostgreSQL, Redis, un journal d’événements |

## Quand choisir Airtable ou Notion

- L’équipe est petite (cinq à dix personnes), personne n’a jamais réclamé de piste d’audit, et la vitesse compte plus que la structure.
- Le travail porte surtout sur des documents (briefs, wikis, comptes rendus) et les enregistrements restent secondaires. Notion est le meilleur wiki ; Facet n’a pas d’équivalent.
- Vous avez besoin aujourd’hui de graphiques, de tableaux croisés ou de vues Gantt, sans connecter un outil BI séparé.
- Vous dépendez de l’écosystème d’intégrations (Slack, Drive, Jira et des centaines d’autres) que ces plateformes ont construit en dix ans.
- Les données ne sont pas sensibles et la facture par siège reste faible, car la plupart des collaborateurs ne font que lire.

## Quand choisir Facet

- **Un auditeur, un client ou un régulateur demande « qui a changé cet enregistrement, et quand ? »**, et la seule réponse honnête avec votre offre actuelle est : « nous ne savons pas ».
- **Des personnes différentes doivent voir des lignes ou des champs différents**, comme des salaires ou des listes de clients, sans diviser les données en copies.
- **Les données doivent rester dans l’UE ou sur vos propres serveurs**, et « acheter l’offre supérieure » n’est pas une réponse acceptable.
- **Les enregistrements doivent survivre à l’outil.** Un client, une machine ou un contrat reste un enregistrement, quelle que soit l’app qui le modifie l’an prochain.
- **Presque tout le monde dans l’entreprise travaille avec les données**, et payer pour chaque éditeur fait croître la facture à chaque embauche.
- **Les fichiers doivent suivre les règles de leurs enregistrements** : contrats, photos et pièces d’identité reçoivent les mêmes règles d’accès que l’enregistrement auquel ils appartiennent.
- **Vous voulez des écrans adaptés, pas seulement les vues standard.** Votre équipe construit avec l’IA l’outil exact dont elle a besoin ; Facet l’héberge, le gouverne et conserve chaque version.

## Utiliser les deux

Ils sont complémentaires :

- **Gardez Notion comme base de connaissances.** Déplacez les enregistrements gouvernés (clients, actifs, dossiers) vers Facet. Un export de l’espace de travail ou un CSV extrait les données ; l’import et l’API de Facet les intègrent.
- **Gardez une base Airtable qui convient à une petite équipe.** Lorsqu’elle contient des enregistrements sensibles, déplacez cette base : Airtable exporte chaque table en CSV et l’API de Facet accepte des synchronisations continues.
- **Liez plutôt que dupliquer.** Gardez un seul système de référence pour les données gouvernées ; laissez les outils d’espace de travail pointer vers lui au lieu de le copier.

Vous ne devez pas tout migrer en une seule opération. Facet s’étend domaine par domaine (un dossier client ici, un journal de matériel là) ; chaque domaine utilise la même connexion, les mêmes rôles, le même historique et les mêmes fichiers. La configuration réalisée une fois sert à tous les domaines suivants.

## Ce que Facet ne fait pas encore

Nous préférons vous le dire nous-mêmes :

- **Facet impose sa propre structure.** Domaines, doctypes, journal d’événements et grants liés aux rôles. Cette structure rend la gouvernance possible ; vérifiez qu’elle correspond à votre façon de travailler avant de vous engager.
- **Il n’existe pas encore de bibliothèque de modèles.** Vous partez de votre propre modèle, construit avec l’assistant ou avec notre équipe.
- **Aucun reporting intégré.** Les extensions d’Airtable et les graphiques de Notion existent aujourd’hui ; avec Facet, vous exportez les données ou connectez un outil BI par l’API.
- **Facet est en bêta.** Son écosystème, sa communauté et ses intégrations sont encore peu développés par rapport à ces deux plateformes.

## Questions fréquentes

**Facet est-il un Airtable auto-hébergé ?**
Non. Airtable est un espace de travail collaboratif qui conserve vos données dans son cloud, avec des fonctions de gouvernance réservées selon l’offre. Facet est une plateforme de données que vous exploitez vous-même, à l’emplacement de votre choix. Les permissions, l’historique et l’hébergement sont inclus sans frais de licence, et les données sont dans votre PostgreSQL.

**Puis-je importer mes données Airtable ou Notion ?**
Oui. Airtable exporte les tables en CSV ; Notion exporte un espace de travail en HTML, Markdown ou CSV. Facet importe des documents et des domaines, et son API accepte des synchronisations continues. Planifiez d’abord la correspondance : les types de champs et les liens demandent des décisions qu’une simple copie de fichiers ne permet pas de trancher. L’assistant peut vous aider à concevoir le modèle cible.

**Vais-je perdre l’aspect tableur ?**
Vous perdez les cellules libres ; vous gardez les vues. L’espace de travail de Facet fournit des vues liste, calendrier, kanban et grille de type tableur, ainsi qu’une page d’édition par document ; l’assistant les configure pour vous. Facet ne repose pas sur des formules ni sur une improvisation cellule par cellule, mais sur une structure définie. Quand une équipe a besoin d’un écran adapté exactement à son travail, elle peut le construire avec un outil IA et le publier sur Facet.

**Combien coûte Facet quand l’équipe grandit ?**
Il n’y a pas de licence par siège. Le logiciel est gratuit à utiliser et à auto-héberger, quel que soit le nombre d’utilisateurs. Vous payez vos serveurs et l’usage IA sur votre propre clé.

**Nous payons déjà Notion. Pourquoi ajouter Facet ?**
Parce qu’ils répondent à des besoins différents. Notion conserve ce que votre équipe écrit ; Facet conserve ce que votre entreprise doit justifier. Voir [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/) pour ce qui arrive quand les outils se multiplient.

## Voir aussi

- [Comparer](/fr/discover/compare/) : toutes les pages de comparaison.
- [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/)
- [Sécurité et gouvernance](/fr/discover/security/)
- [Les périmètres de lignes](/fr/admin/people/row-scopes/) : le fonctionnement des permissions par enregistrement dans Facet.
- [Voir qui a fait quoi](/fr/admin/history/audit/) : l’historique des changements en pratique.

## Sources

- Airtable, tarifs : facturation par siège (éditeurs facturés, lecteurs gratuits), prix des offres, crédits IA, export CSV par table — https://airtable.com/pricing — vérifié le 2026-11-13
- Airtable, présentation des offres : plafonds d’enregistrements (1 000 / 50 000 / 125 000 par base), historique des révisions et instantanés (2 semaines sur Free, 1 an sur Team et Business), plafonds de pièces jointes par base, crédits IA Omni par offre — https://support.airtable.com/docs/airtable-plans — vérifié le 2026-11-13
- Airtable, journaux d’audit : offre Enterprise Scale seulement, rétention de 180 jours — https://support.airtable.com/docs/accessing-enterprise-audit-logs-in-airtable — vérifié le 2026-11-13
- Airtable, résidence des données : Enterprise Scale seulement ; US par défaut ; Europe et Australie ; migration avec interruption ; pas de retour à une offre inférieure — https://support.airtable.com/docs/european-data-residency-at-airtable — vérifié le 2026-11-13
- Fil communautaire Airtable : la restriction par champ dans les offres inférieures demande des contournements — https://community.airtable.com/other-questions-13/how-to-restrict-a-new-collaborator-s-access-to-historical-records-and-sensitive-fields-47259 — vérifié le 2026-11-13
- Notion, tarifs : offres par membre ; permissions granulaires de base de données (lignes où le collaborateur est désigné) à partir de Business ; journal d’audit sur Enterprise ; historique des pages 7 / 30 / 90 jours ; IA groupée ; export de l’espace de travail — https://www.notion.com/pricing — vérifié le 2026-11-13
- Notion, résidence des données : Enterprise seulement ; US par défaut ; régions UE, Tokyo et Séoul — https://www.notion.com/help/data-residency — vérifié le 2026-11-13
- Simone Smerilli, sur les règles d’accès aux bases Notion fondées sur une propriété Person ou Created-by — https://simonesmerilli.com/writing/notion-database-access-rules — vérifié le 2026-11-13
- Reworked, « Bending Spoons Acquires Airtable » (4 août 2026 ; opération en attente de finalisation lors de la vérification) — https://www.reworked.co/digital-workplace/bending-spoons-acquires-airtable-for-1285b/ — vérifié le 2026-11-13
- Les affirmations sur Facet viennent de ce site : [Sécurité et gouvernance](/fr/discover/security/).
