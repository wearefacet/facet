---
type: explanation
title: Facet vs Odoo et les suites ERP
description: Odoo fournit des processus prêts à l’emploi ; vous y adaptez les vôtres ; Facet part des vôtres avec la gouvernance intégrée, et les deux se combinent souvent.
audience: [evaluator]
features: []
sidebar:
  order: 3
verified_at: bd4be053
---

**En résumé :** un ERP couvre les processus que toutes les entreprises partagent : comptabilité, facturation, paie. Facet couvre ceux qui font la spécificité de votre entreprise. Beaucoup d’entreprises ont besoin des deux.

## À qui s’adresse cette page

Votre entreprise ne se contente plus de tableurs et quelqu’un propose une suite ERP (planification des ressources d’entreprise), comme Odoo. Vous vous demandez si un seul système intégré doit tout contenir, y compris les processus qui distinguent votre entreprise. Cette page délimite les deux périmètres et montre où placer chaque besoin.

## La différence fondamentale

Un ERP fournit des processus prêts à l’emploi ; vous adaptez votre entreprise à eux. Le catalogue d’Odoo est vaste et bien intégré : comptabilité, facturation, stocks, fabrication, CRM, RH, paie, site web, point de vente. L’édition Community est open source et gratuite à auto-héberger ; l’édition Enterprise ajoute des apps, des fonctions et des services dans un abonnement par utilisateur.

Facet part du besoin inverse : votre processus, pas un modèle de processus. Vous modélisez vos propres domaines (les doctypes, champs, rôles et vues que votre activité utilise réellement) avec l’assistant IA ou avec notre équipe. La gouvernance est incluse : permissions jusqu’aux lignes et aux champs, historique complet des changements, retour arrière et stockage de fichiers sous les mêmes règles.

### Où le coût se cache : la personnalisation

Les deux approches se rejoignent lorsque votre entreprise s’écarte du modèle.

Dans Odoo, seule l’offre Custom inclut Studio (personnalisation sans code), l’API externe, le multi-sociétés et les modules personnalisés ; l’offre Standard n’exécute aucun code personnalisé. Chaque écart que vous construisez devient du code à porter lors de chaque mise à niveau. Les partenaires Odoo estiment les coûts de mise à niveau en milliers ; ils dépendent des personnalisations plutôt que du volume de données.

Dans Facet, votre modèle repose sur des données, pas sur du code. Les domaines sont versionnés et publiés depuis des brouillons ; le modèle lui-même n’est pas soumis à un cycle de mises à niveau. La modification d’un champ ou l’ajout d’un doctype se fait avec l’assistant dans le produit, et non dans un module qu’un partenaire écrit et maintient.

### Où le coût grandit : l’effectif

Odoo est facturé par utilisateur et par mois, avec un tarif promotionnel la première année, puis un tarif plus élevé au renouvellement et des prix qui varient selon le pays. Studio et l’API sont réservés à l’offre Custom, dont le tarif supérieur s’applique à chaque utilisateur, pas seulement à ceux qui ont besoin de personnalisation. Facet n’a pas de licence par utilisateur : vous payez les serveurs, votre propre usage IA et nos services si vous le souhaitez.

## Comparaison détaillée

| Dimension | Odoo et les suites ERP | Facet |
| --- | --- | --- |
| Objectif principal | Suite métier intégrée : comptabilité, stocks, CRM, RH, fabrication, site web, point de vente | Espace central gouverné pour vos données opérationnelles, avec les apps qui les exploitent |
| Qui construit | L’éditeur fournit les processus ; le personnel et les partenaires les configurent ; Studio (offre Custom) et les modules Python les personnalisent | Vous modélisez vos domaines avec l’assistant IA |
| Propriété et portabilité des données | Odoo Online (hébergé, avec téléchargement de sauvegarde de la base) ; Community en auto-hébergement ; offre Custom : sur site ou Odoo.sh | Votre propre PostgreSQL ; export/import de domaine, API, webhooks |
| Hébergement et résidence des données | Odoo Online, Odoo.sh ou auto-hébergement (Community ou offre Custom) | Auto-hébergement où vous voulez |
| Permissions | Droits d’accès par app et règles d’enregistrement, configurés par modèle | Des rôles avec périmètres de lignes et étiquettes de champs ; Facet les vérifie sur chaque chemin d’accès |
| Audit et historique | Suivi des changements sur les champs que chaque module choisit de suivre ; une piste d’audit complète nécessite un module additionnel | Journal complet des changements sur chaque enregistrement par défaut : qui, quoi, quand ; retour arrière possible pour chaque document. Rétention fixée par vous, globalement ou par doctype |
| Stockage de fichiers | Pièces jointes sur les enregistrements ; app Documents sur les offres payantes | Intégré, sur un stockage compatible S3, sous les mêmes grants que les enregistrements. Volume limité uniquement par votre stockage |
| Modification du modèle | Studio sur l’offre Custom ou modules Python personnalisés portés à chaque mise à niveau | Domaines versionnés, modifiés en brouillons avec l’assistant puis publiés ; aucun code à migrer |
| Apps personnalisées en complément | Créateur de site web et portail ; tout le reste est un module personnalisé | Toute app construite par votre outil IA, sur le SDK, avec connexion OAuth. Facet l’héberge ; son auteur peut la publier et effectuer un retour arrière pour restaurer une version antérieure |
| IA | IA agentique sur l’offre Custom | Assistant intégré et builder sur votre propre clé d’API, tout fournisseur ; assistant intégrable à vos apps ; MCP pour les agents de code. Chaque IA agit dans les limites du rôle de l’utilisateur |
| Logique et automatisation | Règles d’automatisation ; modules personnalisés | Hooks de cycle de vie Lua sur les événements de documents dans un domaine ; mises à jour en temps réel ; webhooks pour piloter des outils d’automatisation externes |
| Rapports et analytique | Rapports dans chaque app, la comptabilité en particulier | Aucun graphique intégré ; un outil de BI lit les données par export ou par l’API, donc les règles de rôles s’appliquent toujours. L’accès direct à la base est un privilège d’administration, hors du modèle de rôles |
| Modules métier prêts à l’emploi | Oui : c’est le principe du produit | Aucun module préconstruit ; vous modélisez ce qui vous est propre avec l’assistant |
| Modèle tarifaire | Par utilisateur et par mois ; One App Free, Standard, Custom ; première année promotionnelle ; prix selon le pays | Gratuit à utiliser et à auto-héberger (code source disponible, BSL 1.1), quel que soit le nombre d’utilisateurs ; services payants seulement si vous le souhaitez |
| Maturité | Suite mature, large réseau de partenaires | Jeune produit en bêta, petit écosystème, fondé sur des technologies éprouvées : PostgreSQL, Redis, un journal d’événements |

## Quand choisir Odoo

- Vous avez besoin de comptabilité, de facturation ou de paie avec les règles fiscales locales. C’est le domaine de prédilection d’un ERP ; Facet ne propose aucune de ces fonctions.
- Vos processus sont standard (du devis à la commande puis à la facture, entrées et sorties de stock) et un flux prêt à l’emploi convient sans adaptation lourde.
- Vous voulez une suite intégrée, un seul éditeur à contacter et un réseau de partenaires pour l’implémentation (Odoo confie les implémentations de taille moyenne à ses partenaires).
- Votre équipe veut des apps mobiles prêtes à l’emploi, du e-commerce et du point de vente, pas une plateforme à adapter à vos besoins.
- L’édition Community et un partenaire couvrent une installation standard avec un petit budget.

## Quand choisir Facet

- **Votre processus central est inhabituel** : une opération de maintenance, un catalogue avec ses propres règles, un processus terrain qu’aucun module ne couvre. L’intégrer à un ERP implique un module personnalisé à porter à chaque mise à niveau.
- **L’ERP gère déjà la finance, mais les données opérationnelles autour ne correspondent pas.** Les enregistrements qualité, le matériel, les dossiers clients et la planification sont dans des tableurs, sans permissions ni historique.
- **Des personnes différentes doivent voir des enregistrements et des champs différents**, et un auditeur peut demander qui a changé quoi.
- **Vous voulez que la partie sur mesure repose sur des données** (versionnées, publiables, portables) plutôt que sur du code soumis à un cycle de mises à niveau.
- **Votre équipe veut des écrans adaptés à son travail.** Elle les construit avec un outil IA et les publie sur Facet, sans projet partenaire ni module à maintenir.
- **L’effectif grandit** et l’outil ne doit pas coûter plus cher à chaque embauche.

## Utiliser les deux

C’est la configuration la plus courante pour les entreprises qui utilisent déjà un ERP :

- **Gardez l’ERP pour la finance** et les processus standard qu’il réalise bien.
- **Placez les domaines opérationnels spécifiques dans Facet** : catalogue, opérations terrain, enregistrements qualité, dossiers clients.
- **Connectez les deux** par l’API externe d’Odoo, l’API de Facet, des webhooks ou un export planifié. Un export Odoo peut initialiser un domaine Facet ; un webhook Facet peut notifier l’ERP lorsqu’un enregistrement change.
- **Donnez à chaque information un seul système de référence.** Évitez de conserver le même enregistrement dans les deux systèmes ; laissez l’un référencer l’autre.

Déplacez un domaine à la fois. Chacun utilise les mêmes comptes, rôles, historique et fichiers que le précédent ; chaque déplacement coûte donc moins cher que le précédent.

## Ce que Facet ne fait pas encore

Nous préférons vous le dire nous-mêmes :

- **Aucun module métier préconstruit** : ni CRM, ni comptabilité, ni stocks, ni RH. Vous modélisez vos domaines avec l’assistant, ce qui demande un temps de conception initial.
- **Il n’y a pas de moteur de workflows inter-domaines.** Les hooks Lua s’exécutent dans un seul domaine. Les workflows qui traversent plusieurs domaines, ou les chaînes de validation, s’exécutent dans un outil d’automatisation comme n8n, piloté par les webhooks ou l’API de Facet.
- **Aucun reporting intégré.** Les rapports par app d’Odoo existent aujourd’hui ; avec Facet, vous exportez les données ou connectez un outil BI par l’API.
- **Facet est en bêta.** La maturité d’Odoo, son réseau de partenaires et sa comptabilité adaptée aux règles locales sont de réels avantages que Facet n’égale pas.

## Questions fréquentes

**Facet fait-il de la comptabilité ?**
Non. Facet n’a ni comptabilité, ni facturation, ni paie, ni localisation fiscale ; pour ces besoins, utilisez un ERP. Facet couvre les domaines opérationnels qui les entourent. Si vous avez besoin de comptabilité maintenant, un ERP est la bonne réponse.

**Facet deviendra-t-il un ERP ?**
Non. Facet conserve vos données opérationnelles et les apps qui les exploitent ; la comptabilité, la facturation et la paie restent dans un ERP. La différence va plus loin que les modules : un domaine repose sur des données modélisées. L’assistant le construit avec vous et vous pouvez l’exporter ; aucun module personnalisé n’est à porter lors des mises à niveau.

**Nous utilisons déjà Odoo. Où se place Facet ?**
Autour d’Odoo. Les entreprises conservent généralement Odoo pour la finance et les flux standard, et déplacent les données opérationnelles spécifiques (celles qui deviendraient sinon des modules Odoo personnalisés) dans des domaines Facet, connectés par l’API ou des webhooks.

**Faut-il personnaliser Odoo ou modéliser le processus dans Facet ?**
Prenez en compte le coût de la personnalisation sur toute sa durée de vie, pas seulement son coût de construction. Un module Odoo personnalisé doit être revalidé à chaque mise à niveau, et le coût de celle-ci grandit avec la personnalisation. Il exige aussi l’offre Custom pour chaque utilisateur. Un domaine Facet repose sur des données : il survit aux changements de version, vous pouvez l’exporter et l’assistant peut le modifier avec vous.

**Lequel adopter en premier ?**
Si la comptabilité et les processus standard posent problème, commencez par l’ERP. Si le problème porte sur des données opérationnelles spécifiques qui exigent permissions et historique, Facet peut être déployé en premier ; l’ERP pourra ensuite être connecté par l’API.

**Facet importe-t-il les données d’Odoo ?**
Oui, par l’export ou l’API externe d’Odoo. L’import met en correspondance les données avec votre modèle de domaine Facet ; il n’existe pas de connecteur Odoo prêt à l’emploi, donc planifiez la correspondance.

## Voir aussi

- [Comparer](/fr/discover/compare/) : toutes les pages de comparaison.
- [Facet vs « laisser l’IA tout coder »](/fr/discover/compare/vs-ai-built-apps/)
- [Facet vs les bases Airtable et Notion](/fr/discover/compare/vs-airtable-notion/) : le volet le plus léger de la même question.
- [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/) : la façon dont Facet modélise vos processus.
- [Partage entre domaines](/fr/build/model/relations/across-domains/) : la réplication contrôlée de champs entre domaines.

## Sources

- Odoo, éditions : deux versions, Community (open source) et Enterprise (sous licence), avec la comparaison fonction par fonction — https://www.odoo.com/page/editions — vérifié le 2026-11-13
- Odoo, tarifs : offres One App Free, Standard et Custom ; prix US ($24.90 la première année, puis $31.10 par utilisateur et par mois sur Standard, facturation annuelle) ; l’offre Custom inclut Studio, l’API externe, les modules personnalisés, le multi-sociétés, Odoo.sh et l’hébergement sur site ; conditions de la remise de première année ; implémentations des grandes entreprises confiées à des partenaires ; prix variables selon le pays de navigation, pas selon le pays de facturation — https://www.odoo.com/pricing — vérifié le 2026-11-20
- Les chiffres de coût de mise à niveau d’Odoo sont des estimations de partenaires, pas des chiffres de l’éditeur : Ventor, sur un coût de mise à niveau déterminé par les personnalisations — https://ventor.tech/services/odoo-upgrade/ — et Ecosire, sur les fourchettes de coût de migration de version — https://ecosire.com/blog/odoo-migration-v17-to-v18-guide — vérifié le 2026-11-13
- Activepieces, sur Studio et l’API externe qui exigent l’offre Custom ; la comparaison des offres figure sur https://www.odoo.com/pricing — https://www.activepieces.com/blog/odoo-pricing-2026-plans-hosting-and-implementation — vérifié le 2026-11-13
- Les affirmations sur Facet viennent de ce site : [Brouillons, éditeurs et publication](/fr/build/model/in-app/drafts-and-publishing/).
