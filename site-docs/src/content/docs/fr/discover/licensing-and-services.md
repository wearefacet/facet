---
title: Licence et services
description: Ce que la licence BSL 1.1 autorise, quand les versions passent sous Apache 2.0 et où trouver de l’aide.
type: explanation
audience: [evaluator, developer, operator]
features: []
verified_at: eee55a2
sidebar:
  order: 7
---

Avant de bâtir votre solution sur un produit, lisez sa licence. Celle de Facet est volontairement courte et souple : elle interdit une seule opération commerciale et autorise presque tout le reste. Cette page en explique le contenu en mots simples. Les fichiers de licence du dépôt font foi ; cette page en est le résumé.

## La licence en un paragraphe

Facet est un logiciel à source disponible sous la Business Source License 1.1 (BSL 1.1), publiée par Amplitude Solutions Ltd. La BSL n’est pas une licence open source ; elle le précise elle-même. Vous pouvez utiliser, modifier, forker et redistribuer Facet, et l’exécuter en production. Chaque version passe sous Apache 2.0 quatre ans après sa publication et le reste.

## Ce que vous pouvez faire

| Vous pouvez | Pourquoi |
| --- | --- |
| Exécuter Facet en production pour votre propre organisation | L’utilisation en production par l’utilisateur est autorisée. |
| Le modifier, le forker et en redistribuer des copies | La licence accorde à tous les droits de copie, de modification et de redistribution. |
| Construire des apps et des domaines sur Facet et les vendre, y compris des apps accessibles au public | Votre application est votre produit ; la licence ne restreint pas votre application. |
| Vendre des services autour de Facet : conseil, développement, migration, support, formation | L’Additional Use Grant autorise les services fournis à des tiers. |
| Héberger et exploiter Facet pour un client dans le cadre d’un contrat de services | L’Additional Use Grant couvre l’hébergement infogéré dans le cadre d’un contrat. |
| Vendre des modèles de domaines, des packs de doctypes ou des extensions que vous avez créés | Vos créations vous appartiennent ; la licence couvre le code de Facet, pas le vôtre. |

## Ce qu’elle bloque

Deux utilisations nécessitent une licence commerciale auprès de l’éditeur :

- **Une offre Facet en libre-service** : un service où des tiers s’inscrivent et provisionnent eux-mêmes des instances ou des locataires Facet. Cela couvre l’inscription à un SaaS, le provisionnement automatisé via un portail, une API ou une place de marché, ainsi que des offres standard publiées que n’importe qui peut acheter sans négociation.
- **Les déploiements publics en un clic** — proposer Facet au public sous forme d’images de conteneurs ou de VM prêtes à l’emploi, d’installateurs ou d’offres publiées sur une place de marché cloud.

Le test donné par la page de questions-réponses de la licence est le suivant : Facet est-il le produit lui-même, vendu en libre-service ? Dans ce cas, une licence commerciale est nécessaire. Facet est-il l’outil que vous utilisez pour servir un client précis dans le cadre d’un accord ? Dans ce cas, c’est autorisé.

Certains cas n’ont pas de réponse nette : un produit qui intègre Facet, un service de démonstration public gratuit ou un programme de partenariat. Écrivez à l’éditeur avant le lancement : [contact@amplitude-solutions.com](mailto:contact@amplitude-solutions.com), le contact désigné dans la licence. Les autres arrangements de licence utilisent la même adresse.

## Vos données et votre travail

La licence couvre uniquement le code de Facet. Vos domaines, types d’enregistrements, apps, modèles et données vous appartiennent. Facet stocke vos documents ; la licence ne revendique aucun droit sur ces éléments.

## La conversion au bout de quatre ans

Chaque version est publiée sous BSL 1.1. Quatre ans après sa publication, elle passe sous l’Apache License, Version 2.0. Les versions anciennes restent sous Apache 2.0. Les plus récentes conservent leur propre délai de quatre ans. La conversion figure dans le texte de la licence, pas dans une promesse sur un site web.

## Contribuer

Pour contribuer, vous devez signer un Contributor License Agreement (CLA). Il a un seul objectif : permettre à l’éditeur de conserver une licence unique pour tout le code, afin que chaque version puisse passer sous Apache 2.0 à la date prévue. Vous conservez la propriété de vos contributions. Vous concédez une licence, pas votre copyright. La signature se fait via l’app CLA Assistant lors de votre première pull request. Une signature couvre vos contributions suivantes. Voir [CLA.md](https://github.com/wearefacet/facet/blob/master/CLA.md).

## Marques

Le nom Facet, le logo et les noms des distributions et services officiels sont la propriété d’Amplitude Solutions Ltd. La licence n’accorde aucun droit sur les marques. Une page séparée précise ce que vous pouvez faire :

- **Les références exactes sont autorisées** : « basé sur Facet », « s’exécute sur Facet », « fonctionne avec Facet », « conseil Facet », « modèles de domaines Facet ».
- **Ne nommez pas une distribution, une image, un installateur ou une offre hébergée « Facet »**, ni avec un nom prêtant à confusion. Si vous distribuez un fork, donnez-lui un autre nom.
- **Ne présentez pas votre offre comme officielle ou certifiée** et n’utilisez pas le logo sans autorisation écrite.
- **Trois termes restent réservés à l’éditeur** : « official », « certified » et « Facet Cloud ».

Voir [TRADEMARKS.md](https://github.com/wearefacet/facet/blob/master/TRADEMARKS.md).

## Où trouver de l’aide

Le support de Facet passe par son dépôt : [github.com/wearefacet/facet](https://github.com/wearefacet/facet). Lisez le code source, ouvrez un ticket et lisez les fichiers de licence — [LICENSE](https://github.com/wearefacet/facet/blob/master/LICENSE), [LICENSING.md](https://github.com/wearefacet/facet/blob/master/LICENSING.md), [TRADEMARKS.md](https://github.com/wearefacet/facet/blob/master/TRADEMARKS.md) et [CLA.md](https://github.com/wearefacet/facet/blob/master/CLA.md). La documentation que vous lisez couvre le produit. Le dépôt contient les règles d’ingénierie qui le sous-tendent.

## Voir aussi

- [Facet est-il fait pour vous ?](/fr/discover/is-it-right-for-you/) — ce qu’il faut pour le faire fonctionner.
- [Sécurité et gouvernance](/fr/discover/security/) — les affirmations qu’une revue vérifie.
- [Déployer en production](/fr/admin/install/production/) — le parcours d’auto-hébergement.
