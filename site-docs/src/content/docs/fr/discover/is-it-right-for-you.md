---
title: Facet est-il fait pour vous ?
description: Voyez où Facet convient, où il ne convient pas et ce qu’il faut pour le faire fonctionner.
type: explanation
audience: [evaluator]
features: []
verified_at: 4c53b76d
sidebar:
  order: 4
---

Facet impose sa propre approche : un modèle unique de domaines, de rôles et d’historique, appliqué à chaque écriture. Ce modèle permet de s’appuyer sur Facet. Il explique aussi pourquoi Facet ne convient pas à certains besoins. Cette page présente les deux cas pour vous aider à décider avant l’installation.

## Quand Facet convient

Si la plupart de ces lignes vous décrivent, Facet est conçu pour vous.

| Quand | Ce que Facet vous apporte | À la place de |
| --- | --- | --- |
| **Le métier construit ses propres outils** | Une personne qui connaît le métier décrit l’outil à un agent IA de programmation et le livre. Facet prend en charge les comptes, les droits, l’historique et l’hébergement. L’app reste donc petite. | Un backend sur mesure derrière chaque app |
| **Les enregistrements doivent survivre aux apps** | Un client reste un client, quel que soit l’outil qui le modifie ensuite. Supprimez une app : les données, les règles et l’historique restent. | Des données enfermées dans chaque app |
| **Chacun doit voir des lignes et des champs différents** | Un commercial voit ses propres clients. L’entrepôt ne voit pas les prix d’achat. Les mêmes règles s’appliquent dans chaque app et dans l’API. | Des contrôles de droits codés à la main dans chaque app |
| **La traçabilité fait partie du métier** | Chaque modification est enregistrée : qui l’a faite, quand et via quelle app. Vous avez la réponse lorsqu’un auditeur la demande. Vous fixez la durée de conservation de l’historique. | Des scripts d’audit et une journalisation ad hoc |
| **Le temps de développement est limité** | La connexion, les droits et l’audit sont construits une fois sur la plateforme pour toutes les apps. Une petite équipe peut livrer de nombreux outils. | La gestion de l’authentification recréée pour chaque outil |
| **Vos processus sont les vôtres** | Vous décrivez un domaine — ses types d’enregistrements, ses champs et ses règles — dans un brouillon. Vous le vérifiez, puis vous le publiez. | Un module packagé auquel vous devez adapter votre travail |
| **Les données doivent rester sur votre infrastructure** | Facet est auto-hébergé. Vos données sont stockées dans votre PostgreSQL et votre stockage de fichiers, sur l’infrastructure où vous l’exécutez. | Un fournisseur qui conserve vos données |

Facet remplace la pile technique sous l’app, pas l’app elle-même. L’app reste ainsi assez petite pour être jetable.

## Quand Facet ne convient pas

D’abord, une précision sur le volume : les données métier d’une organisation ne constituent pas une charge lourde. Des millions d’enregistrements et des dizaines de milliers de nouveaux chaque jour représentent un volume courant pour Facet sur une configuration standard. Facet utilise PostgreSQL pour le stockage. Sa mise à l’échelle suit celle de PostgreSQL.

La limite concerne les données écrites par des machines plutôt que par l’activité humaine. Facet vérifie chaque écriture et conserve son historique. Ce coût est négligeable pour un enregistrement client ou une commande. Il représente du gaspillage pour un flux de clics ou de mesures de capteurs. Exécutez ces charges dans un stockage conçu pour elles, à côté de Facet, et gardez Facet comme système de référence.

| Quand | Pourquoi Facet ne convient pas | À utiliser à la place |
| --- | --- | --- |
| **Vous ingérez des événements à un rythme machine** | Flux de clics, données de capteurs, journaux et pixels de suivi arrivent à des milliers d’écritures par seconde. Ils nécessitent un stockage append-only avec purge selon la rétention, pas un enregistrement vérifié et versionné pour chaque événement. | Une base de séries temporelles ou un magasin d’événements |
| **Vous produisez des statistiques et des analyses** | Les listes et les filtres servent aux opérations quotidiennes, pas aux analyses par agrégation sur tout l’historique. | Un moteur d’analytique alimenté par des exports |
| **Vous construisez un produit grand public** | Facet sert les membres d’une organisation : le personnel, les partenaires et un ensemble connu de clients. Les comptes proviennent d’invitations et du SSO. Il n’y a pas d’inscription publique. Facet n’est pas conçu pour des millions d’utilisateurs finaux anonymes. | Une pile grand public sur mesure |
| **Vous servez plusieurs sociétés clientes** | Un déploiement sert une organisation. Facet n’isole pas les locataires les uns des autres. | Une architecture multi-tenant dédiée |
| **Vous devez suivre l’architecture informatique de votre entreprise** | Facet applique son modèle tel quel : domaines, types d’enregistrements, rôles et journal des mutations. Il ne s’adapte pas à votre architecture. | Des services sur mesure autour de votre architecture |
| **Vous voulez un service hébergé** | Facet est un logiciel auto-hébergé ; vous exploitez les serveurs. | Une plateforme hébergée |

## Ce qui n’est pas encore intégré

Chaque point ci-dessous peut être vérifié dans le code source et possède une solution de contournement. La plupart sont prévus pour une version future.

| Non intégré | À faire à la place |
| --- | --- |
| **Rapports et graphiques** | Exportez les données ou lisez-les via l’API. Un outil BI s’y connecte avec les mêmes règles de rôle. |
| **Un moteur de workflow** | Les hooks d’événement et les webhooks réagissent à des événements isolés. Les flux en plusieurs étapes et les chaînes d’approbation entre domaines nécessitent un outil externe. |
| **Modules métier préconstruits** (CRM, comptabilité, stocks, RH) | Modélisez vos propres domaines dans **Builder**. L’assistant vous aide. Des fournisseurs livrent des domaines complets sous forme de packages signés sur une place de marché — voir [Installer des packages](/fr/admin/apps-access/packages/). |
| **Passkeys** | Connectez-vous avec un mot de passe et la MFA, avec le SSO ou avec des clés API. |
| **Une app mobile** | Utilisez l’espace de travail web ou construisez un client sur l’API. |

## Ce qu’il faut pour le faire fonctionner

- **Un serveur que vous contrôlez.** PostgreSQL 14 ou plus récent et Redis. Un exemplaire de chacun suffit pour la plupart des installations. La liste complète figure dans [Prérequis système](/fr/admin/install/requirements/).
- **Docker avec Compose** pour l’installation par conteneurs. La pile livrée compte cinq services derrière une passerelle TLS. Vous pouvez aussi construire depuis le code source.
- **Un fichier de configuration par environnement.** Les valeurs secrètes peuvent venir de variables d’environnement plutôt que du fichier.
- **Un compte administrateur**, créé par l’initialisation au premier démarrage.
- **Quelqu’un pour modéliser le premier domaine.** Aucun code n’est nécessaire : vous travaillez dans **Builder**, avec l’assistant.
- **Environ une heure** pour l’essayer : [Votre première heure](/fr/build/first-hour/).

### Un produit jeune, avec une porte de sortie

Les versions de Facet portent encore des numéros 0.x et son écosystème reste petit. En échange, vous détenez le code source et chaque version passe sous Apache 2.0 après quatre ans. Voir [Licence et services](/fr/discover/licensing-and-services/).

## Décidez en un après-midi

Exécutez la pile, parcourez l’interface et construisez un petit domaine. [Exécuter Facet](/fr/build/first-hour/run-facet/) propose le parcours complet. Voici la version courte :

1. Lancez la pile avec une seule commande dans un dossier vide. Elle écrit les fichiers de la pile, démarre les cinq conteneurs et crée l’administrateur par initialisation :

   ```sh
   pnpx @facetapp/cli dev:install
   ```

2. Connectez-vous à `https://facet.localhost:3443` avec `admin@example.tld` / `admin`, et suivez la visite de bienvenue.
3. Parcourez l’espace de travail : listes, filtres et historique des documents.
4. Construisez un petit domaine. Suivez [Modéliser votre premier domaine](/fr/build/first-hour/first-domain/) pour le parcours guidé ou consultez [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) pour la référence.

Si l’étape 4 vous a pris environ une heure et si la plupart des lignes de [Quand Facet convient](#quand-facet-convient) vous décrivent, Facet vous convient.

## Voir aussi

- [Pourquoi Facet](/fr/discover/why-facet/) : les problèmes à l’origine du modèle.
- [Une journée chez Brightwater](/fr/discover/a-day-at-brightwater/) : le produit dans une histoire.
- [Sécurité et gouvernance](/fr/discover/security/) : les points qu’une revue de sécurité examine.
- [Licence et services](/fr/discover/licensing-and-services/) : ce que la licence vous permet de faire.
- [Déployer en production](/fr/admin/install/production/) : le parcours d’installation complet.
