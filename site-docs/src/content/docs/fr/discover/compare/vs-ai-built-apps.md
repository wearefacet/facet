---
type: explanation
title: 'Facet vs « laisser l’IA tout coder »'
description: L’IA peut construire votre outil en un après-midi ; Facet fournit la base protégée dont vos données et vos collègues ont besoin.
audience: [evaluator, developer]
features: []
sidebar:
  order: 1
verified_at: bd4be053
---

**En résumé :** conservez le vibe coding. Sans Facet, l’IA construit l’app *et* tout son socle, qu’elle reconstruit pour chaque app. Avec Facet, elle ne construit que les écrans, sur des données protégées qui survivent à l’app.

## À qui s’adresse cette page

Vous dirigez une organisation de 20 à 200 personnes, ou vous y travaillez. Un membre de votre équipe — peut-être sans formation en programmation — vous montre un outil fonctionnel qu’une IA a construit en un après-midi : suivi de devis, journal de maintenance ou pipeline de recrutement. Il fonctionne, et les collègues veulent déjà l’utiliser.

Cette page vous aide à décider sur quel socle cet outil doit reposer avant que des données réelles et des collègues n’en dépendent.

## La différence fondamentale

Partons d’un constat : l’IA peut construire un outil métier fonctionnel en quelques heures. Construire l’app n’est plus la partie difficile, et Facet ne vous demande pas d’arrêter.

Cette page ne compare pas l’IA à une plateforme. Dans les deux cas, l’IA construit. La question porte sur le socle de l’app : son seul code généré, ou une couche gouvernée sous-jacente.

Un outil que plusieurs personnes utilisent chaque semaine exige plus que des écrans :

- une connexion pour chaque personne, avec une réinitialisation du mot de passe qui fonctionne ;
- des rôles, pour qu’un stagiaire ne voie pas les salaires ;
- un contrôle par enregistrement, pour qu’une liste de clients ne soit pas exposée parce qu’un lien a été partagé ;
- un historique indiquant qui a modifié quoi, et un moyen d’annuler ;
- des sauvegardes ;
- un emplacement pour les fichiers, avec les mêmes règles d’accès que les enregistrements ;
- l’hébergement, TLS (le cadenas dans le navigateur), les mises à jour et les correctifs de sécurité ;
- une personne qui comprend encore tout cela après le départ de l’auteur initial.

Une app générée par l’IA reconstruit cette liste pour chaque projet, souvent partiellement, sans que personne vérifie ce qui manque. Chaque nouvelle app ajoute un élément à déployer, héberger, corriger et expliquer. La personne qui l’a demandée ne sait généralement pas le faire seule. La dixième app demande autant de plomberie que la première.

### Ce que dit la recherche

Le code écrit par l’IA fonctionne, mais il doit être vérifié. Une étude Veracode de 2025 a porté sur plus de 100 modèles de langage. Face à deux façons d’écrire le même code, l’une sécurisée et l’autre non, les modèles ont choisi la non sécurisée dans 45 % des tâches. Les modèles plus grands ou plus récents n’ont pas fait mieux. D’autres recherches montrent que des instructions de sécurité explicites dans le prompt améliorent les résultats. Un utilisateur métier ne sait pas quelles instructions donner.

Le problème apparaît à grande échelle. En octobre 2026, UpGuard a analysé environ 300 000 domaines et trouvé 16 326 bases de données Supabase avec des tables lisibles par tous ; plus de la moitié contenaient des indicateurs de données personnelles. Les chercheurs concluent que ces apps sont construites par des agents de code IA et que leurs responsables ne savent pas comment la base est configurée. Dans une base exposée, un service de coaching à l’immigration stockait des noms de clients avec des mots de passe en clair. En février 2026, le backend Supabase d’un réseau social d’agents IA a exposé 35 000 adresses e-mail et 1,5 million de tokens d’API (fuite découverte par Wiz).

Cela ne signifie pas que l’IA a construit une mauvaise app. Une app générée ne doit pas décider qui peut lire quel enregistrement. Ce rôle revient à la couche sous-jacente, construite une fois, testée une fois et partagée par toutes vos apps.

<!-- d2
prompt: "You describe the tool" {class: external}
build: "The AI writes the app"
choice: "What does it stand on?" {class: decision}
justAI: "Login, roles, audit, files, hosting rebuilt per app" {class: warn}
facet: "OAuth sign-in, rights subset of your role"
enforce: "Facet enforces permissions, history, files"
records: "Records outlive the app" {class: ok}

prompt -> build
build -> choice
choice -> justAI: Just AI
choice -> facet: AI on Facet
facet -> enforce
enforce -> records
-->
<div class="d2-diagram">
<img class="d2-diagram__img d2-diagram__light" src="/diagrams/9ba49688-light.svg" alt="You describe the tool" loading="lazy" />
<img class="d2-diagram__img d2-diagram__dark" src="/diagrams/9ba49688-dark.svg" alt="You describe the tool" loading="lazy" />
</div>

## Comparaison détaillée

| Dimension | IA seule | Frontend IA + Facet |
| --- | --- | --- |
| Objectif principal | Ce que le prompt demandait | La même app, sur des données gouvernées |
| Qui construit quoi | Vous et l’IA, à chaque couche : données, permissions, écrans, hébergement | L’IA écrit les écrans ; Facet fournit déjà les données, les droits, l’historique et l’hébergement |
| Propriété et portabilité des données | Là où l’IA les a placées : base générée, tableur, fichiers sur un ordinateur portable | Votre propre PostgreSQL ; export/import de domaine, API, webhooks |
| Hébergement et résidence des données | Vous l’hébergez, ou elle se trouve sur une offre gratuite quelque part | Auto-hébergé ; vous choisissez l’emplacement des données. Dimensionnez l’hôte selon votre propre charge |
| Déploiement de l’app | Un serveur, un pipeline, un domaine, un certificat, et une personne qui sait les assembler | Téléversez dans Facet les fichiers produits. Aucun serveur, aucun pipeline ; toute version antérieure peut être restaurée |
| Permissions | Ce qui a été généré, s’il y en a, et rarement relu | Des rôles avec des grants par ligne et par champ ; Facet les vérifie sur chaque chemin d’accès |
| Audit et historique | Seulement si quelqu’un l’a demandé, avec une implémentation différente dans chaque app | Chaque changement est enregistré par défaut : qui, quoi, quand ; retour arrière possible pour n’importe quel document |
| Stockage de fichiers | Au cas par cas : disque local ou bucket cloud avec ses propres règles | Intégré, sur un stockage compatible S3, sous les mêmes grants que les enregistrements |
| Apps personnalisées | C’est l’app elle-même | Votre app vibe-codée sur le SDK, avec connexion OAuth ; Facet héberge ses fichiers |
| IA | Un seul générateur ; l’IA intégrée à l’app reste votre responsabilité | Le même générateur, plus un assistant intégré, un assistant intégrable à vos apps et MCP pour les agents de code, le tout limité au rôle de l’utilisateur |
| Logique et automatisation | Ce qui a été généré, pour chaque app | Des scripts Lua dans un domaine ; des mises à jour en temps réel ; des webhooks |
| Rapports et analytique | Seulement si cette fonction a été construite | Aucun tableau de bord intégré ; un outil de BI lit les données par export ou par l’API, donc les règles de rôles s’appliquent toujours. L’accès direct à la base est un privilège d’administration, hors du modèle de rôles |
| Modules métier prêts à l’emploi | Non | Aucun module préconstruit ; l’assistant intégré modélise votre domaine avec vous, ou notre équipe le conçoit |
| Coût | Tokens de modèle, puis hébergement, TLS, maintenance et votre temps, pour chaque app | Gratuit à utiliser et à auto-héberger (code source disponible, BSL 1.1) ; vous fournissez votre propre clé IA ; services payants seulement si vous le souhaitez |
| Maturité | Chaque app part de zéro | Produit en bêta sur des fondations éprouvées : PostgreSQL, Redis, un journal d’événements |

## Quand choisir l’IA seule

Utilisez l’IA seule, sans socle sous-jacent, dans ces cas :

- l’outil est jetable : une démo pour vendredi ou une expérience pour déterminer vos besoins réels ;
- une seule personne l’utilise, donc aucun rôle n’est à modéliser ;
- aucune donnée sensible n’y entre, et perdre les données impose de reconstruire l’outil, pas de gérer une fuite de données ;
- personne ne comptera dessus dans six mois.

Dès que l’une de ces conditions n’est plus remplie, l’outil mérite un socle durable.

## Quand choisir l’IA avec Facet

- **Plusieurs personnes comptent sur l’outil chaque semaine**, et les enregistrements doivent survivre à l’app. Un client reste un client, quel que soit l’outil qui modifie sa fiche.
- **Des personnes différentes doivent voir des enregistrements différents** : salaires, listes de clients, clauses de contrat.
- **Quelqu’un demandera qui a changé quoi, et quand** : un auditeur, un client, un responsable ou un régulateur. Si l’outil contient des données personnelles sur des clients ou des employés dans l’UE, le RGPD s’applique, quel que soit l’auteur du code.
- **Les fichiers vont avec les enregistrements** : contrats, photos, pièces d’identité.
- **Vous voulez continuer à construire avec l’IA** sans reconstruire la plomberie à chaque fois.
- **La personne qui construit l’outil doit pouvoir le livrer.** Aucun serveur, aucun pipeline, aucun ticket au service informatique : l’utilisateur métier qui a décrit l’app peut la déployer et effectuer un retour arrière pour restaurer une version antérieure.
- **Vous prévoyez plusieurs outils.** La première app met en place les comptes, les rôles, l’audit, les fichiers et l’hébergement. Chaque app suivante s’appuie sur cet existant ; elle est donc plus rapide et moins coûteuse à réaliser que la précédente.

## Utiliser les deux : prototyper avec l’IA, livrer sur Facet

Les deux approches ne s’opposent pas ; l’une peut devenir l’autre.

Continuez à prototyper avec votre outil IA. Quand un prototype doit gérer des données réelles, connectez-le à Facet :

1. Un administrateur enregistre l’app dans Facet. Elle connecte les utilisateurs par OAuth (un standard ouvert d’autorisation) ; elle ne voit ni ne stocke jamais de mot de passe, et vous ne construisez pas d’écran de connexion.
2. L’app reçoit un token lié à sa propre clé ; un token copié est refusé partout ailleurs. Ses droits ne dépassent jamais ceux du rôle de l’utilisateur connecté ni ceux du grant de l’app.
3. Votre outil IA construit les écrans avec le SDK Facet (kit de développement logiciel). Facet héberge les fichiers finis : aucun hébergement séparé, aucun pipeline de déploiement. La personne qui a construit l’app peut la publier et restaurer une version antérieure si la nouvelle est défectueuse. Voir [Le SDK TypeScript](/fr/build/apps/data/sdk/).
4. Un appel ajoute l’assistant intégrable à l’app. Il hérite du rôle de l’utilisateur connecté et n’agit que dans les limites de ce rôle.

Des agents de code peuvent aussi se connecter à Facet par MCP (Model Context Protocol, un standard qui permet aux outils IA d’appeler les fonctions d’un produit) et travailler avec un rôle fixe que vous choisissez. Facet vérifie chaque appel, quel que soit l’auteur du code. Voir [Qu’est-ce que Facet](/fr/discover/why-facet/).

Gardez les prototypes jetables hors du stockage gouverné. Facet intervient lorsque les données justifient une gouvernance.

Ensuite, ajoutez les domaines un par un. Un domaine est une partie du métier, comme les clients, le matériel ou le recrutement. La gouvernance mise en place une fois (comptes, rôles, historique, fichiers) sert à chaque domaine suivant. Un espace central gouverné pour vos données, une facette par partie du métier.

## Ce que Facet ne fait pas encore

Nous préférons vous le dire nous-mêmes :

- **Facet est en bêta.** L’écosystème, la communauté et les intégrations tierces sont encore peu développés.
- **La logique est limitée à un domaine.** Les scripts Lua s’exécutent dans un domaine. Les workflows qui traversent plusieurs domaines, ou les chaînes de validation, s’exécutent dans un outil d’automatisation comme n8n, piloté par les webhooks ou l’API de Facet.
- **Aucun reporting intégré.** Exportez les données ou connectez un outil BI (business intelligence) par l’API.
- **Facet n’est pas un backend d’applications complet.** Une logique serveur complexe et personnalisée nécessite toujours vos propres services.
- **Facet gouverne les données, pas les écrans.** Il ne relit pas le code écrit par l’IA ; une interface générée peut donc rester maladroite ou incorrecte. Facet garantit qu’un écran maladroit ne peut ni lire ni modifier des données auxquelles l’utilisateur n’a pas accès.

## Questions fréquentes

**L’IA peut aussi écrire la connexion et les permissions. Pourquoi une plateforme ?**
Elle le peut, et parfois elle le fait bien. Mais chaque app les réimplémente, chaque implémentation porte son propre risque, et vous les maintenez toutes indéfiniment. Dans Facet, les règles appartiennent aux données, pas à une app. Supprimez l’app : les règles, l’historique et les enregistrements restent.

**De quoi l’IA reste-t-elle responsable dans cette configuration ?**
Les écrans. Facet prend en charge l’identité, les permissions, l’audit, les fichiers et l’hébergement. L’IA écrit avec le SDK et ne peut pas s’accorder de droits.

**L’assistant voit-il tout ?**
Non. L’assistant intégré et l’assistant intégrable agissent dans les permissions de l’utilisateur courant ; les agents de code se connectent par MCP avec un rôle fixe que vous choisissez. Vous fournissez votre propre clé d’API de modèle ; vous choisissez donc aussi le fournisseur.

**Et si l’app générée est défectueuse ?**
Supprimez-la. Les données, les rôles et l’historique restent. Construisez la version deux sur le même socle. C’est le principe : les apps sont désormais jetables, pas vos données.

**Une personne non développeuse peut-elle déployer et mettre à jour l’app ?**
Oui, et cette opération est sûre par conception. Facet sert les fichiers de l’app ; publier une nouvelle version ne demande ni serveur ni pipeline. L’app peut changer aussi souvent que son propriétaire le souhaite ; le modèle de données, les permissions et l’historique ne sont pas modifiables depuis l’app. Si une version est défectueuse, restaurez la précédente. Dans le pire cas, c’est un mauvais écran pendant quelques minutes, jamais une fuite de données ou un enregistrement perdu.

**Qui maintient l’ensemble après le lancement ?**
Pour l’app, personne ne maintient autre chose que les écrans. L’hébergement, TLS, la connexion, les permissions, les sauvegardes et les correctifs de sécurité résident dans Facet et ne sont maintenus qu’une fois pour toutes les apps ; vous les maintenez lorsque vous auto-hébergez Facet.

**Ce choix nous rend-il captifs de Facet ?**
Moins qu’avec une app générée. Vos enregistrements sont dans un PostgreSQL standard, sur votre propre serveur si vous le choisissez. Vous pouvez exporter n’importe quel domaine, tout lire par l’API et accéder au code source.

**Pouvons-nous commencer sans développeur ?**
Oui. L’espace de travail fournit des vues liste, calendrier et kanban, ainsi qu’une page d’édition par document, générées à partir de modèles de vue écrits par l’assistant. Le travail quotidien sur les données ne demande aucun code. Pour un écran de workflow spécifique, utilisez un outil IA avec le SDK.

**Faut-il tout déplacer d’un coup ?**
Non. Commencez par un domaine : les enregistrements qui posent le plus de problèmes dans les tableurs. Il met en place les comptes, les rôles, l’historique et l’hébergement, que chaque domaine suivant réutilise. La valeur est d’abord limitée, puis elle augmente avec chaque domaine.

## Voir aussi

- [Comparer](/fr/discover/compare/) : toutes les pages de comparaison.
- [Facet vs Supabase et Firebase](/fr/discover/compare/vs-supabase-firebase/) : la version backend pour développeurs de cette question.
- [Facet vs les bases Airtable et Notion](/fr/discover/compare/vs-airtable-notion/) : la version axée sur les tableurs.
- [Qu’est-ce que Facet](/fr/discover/why-facet/)
- [Sécurité et gouvernance](/fr/discover/security/)
- [Licence et services](/fr/discover/licensing-and-services/) : ce que « code source disponible, BSL 1.1 » signifie.

## Sources

- Veracode, « GenAI Code Security Report » 2025 : les modèles ont choisi l’implémentation non sécurisée dans 45 % des 80 types de tâches, sur plus de 100 modèles ; les modèles plus grands et plus récents n’ont pas fait mieux — https://www.veracode.com/press-release/ai-generated-code-poses-major-security-risks-in-nearly-half-of-all-development-tasks-veracode-research-reveals/ — vérifié le 2026-11-13
- UpGuard, « Everything Everywhere : Systemic Data Exposure in Supabase Apps » (octobre 2026) : 16 326 bases avec des tables lisibles sur environ 300 000 domaines ; plus de la moitié avec des indicateurs de données personnelles ; la fuite Moltbook de février 2026 ; l’exemple du coaching à l’immigration — https://www.upguard.com/blog/everything-everywhere-systemic-data-exposure-in-supabase-apps — vérifié le 2026-11-13
- SC World, au sujet des travaux de Backslash : des instructions de sécurité explicites dans les prompts améliorent les résultats des modèles — https://www.scworld.com/news/llms-make-insecure-coding-choices-for-45-of-tasks-study-finds — vérifié le 2026-11-13
- Les affirmations sur Facet viennent de ce site : [Qu’est-ce que Facet](/fr/discover/why-facet/) et [Sécurité et gouvernance](/fr/discover/security/).
