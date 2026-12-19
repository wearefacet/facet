---
title: Une journée chez Brightwater
description: Suivez une journée fictive chez un loueur de matériel pour voir comment les éléments de Facet fonctionnent ensemble.
type: explanation
audience: [evaluator, user]
features: []
verified_at: eee55a2
sidebar:
  order: 3
---

Brightwater Rentals est l’entreprise fictive utilisée dans tous les exemples. Elle loue des tentes, des podiums, du matériel de sonorisation et d’éclairage pour des mariages, des festivals et des événements d’entreprise. Quarante-cinq personnes y travaillent, réparties entre un bureau et un entrepôt. Cette page suit quatre d’entre elles pendant une journée de travail. Observez ce que chacune voit et fait : chaque scène renvoie à la page qui l’explique.

Brightwater organise ses données dans trois **domaines**. Un domaine correspond à un secteur d’activité, avec ses propres types d’enregistrements, champs et règles :

| Domaine | Ce qu’il contient |
| --- | --- |
| `equipment` | Le stock : articles, catégories, tickets de réparation |
| `clients` | Les sociétés qui louent et leurs contacts |
| `rentals` | Les réservations et leurs lignes de matériel |

| Personne | Métier | Ce qu’elle utilise |
| --- | --- | --- |
| Tom Aaland | Commercial | Les réservations et ses propres clients |
| Lucía Ferrer | Cheffe d’entrepôt | Le tableau de l’entrepôt et l’app de sortie |
| Nadia Bertrand | Directrice des opérations | Tout, y compris les coûts, et l’assistant |
| Ravi Menon | Administrateur informatique à temps partiel | Comptes, rôles, piste d’audit |

## Matin : Tom réserve un mariage

Tom vend aux organisateurs de mariages et de festivals. Un client appelle pour réserver six tentes, un podium et la sonorisation pour le deuxième week-end de décembre.

Tom ouvre sa liste de clients et trouve la société de l’organisateur. Il crée une **réservation** pour les 12 et 13 décembre, avec une ligne par matériel. Il applique l’action **Confirmer** à la réservation. Une règle d’automatisation du domaine `equipment` marque alors chaque article de ces lignes comme *sorti* sur le tableau de l’entrepôt. Personne ne peut ainsi réserver les mêmes tentes deux fois.

Deux règles ont agi en arrière-plan. Tom ne voit que les cinq sociétés dont il est gestionnaire de compte ; les clients des autres commerciaux restent invisibles pour lui. Les articles de ses lignes sont désormais marqués *sortis* pour tout le monde, pas seulement pour Tom.

<!-- screenshot: discover-a-day-booking-list -->

Comment les trois domaines sont reliés : [Domaines : chaque métier, ses données](/fr/discover/how-it-works/domains/). Pourquoi Tom ne voit que ses clients : [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

## Midi : Lucía prépare les sorties de matériel

Lucía dirige l’entrepôt. Ses outils sont le tableau de l’entrepôt dans l’espace de travail et une petite app de sortie qui liste les réservations du jour.

C’est une petite app web qui se connecte via Facet. Lucía se connecte une seule fois, avec le compte qu’elle utilise partout. L’app peut uniquement lister les réservations et marquer les articles comme sortis ou rentrés. Une app ne peut jamais faire plus que ce que son utilisateur a le droit de faire.

Elle ouvre un article pour signaler une paroi de tente déchirée. Elle voit sa catégorie, son état et ses tickets de réparation. Elle ne voit pas son prix d’achat : son rôle masque ce champ. Elle ajoute une photo du dégât au ticket de réparation et mentionne Tom, qui doit être informé avant la prochaine location.

<!-- screenshot: discover-a-day-warehouse-board -->

Pourquoi une app reste petite et qui peut en construire une : [Apps rapides à créer et à remplacer](/fr/discover/how-it-works/apps/). Champs masqués et règles de lignes : [Rôles : qui voit et fait quoi](/fr/discover/how-it-works/roles/).

## Après-midi : Nadia demande à l’assistant

Un client demande à Nadia, la directrice des opérations, si Brightwater peut prendre en charge un événement d’entreprise le 12 décembre. Nadia demande à l’assistant, avec ses propres mots : *« Quelles tentes sont libres le 12 décembre ? »*

L’assistant répond à partir des données de Brightwater. Il agit avec le rôle de Nadia. Il voit donc les coûts et toutes les réservations, comme elle. Si elle lui demande une modification, celle-ci est enregistrée dans l’historique sous son nom, jamais sous celui de l’assistant.

<!-- screenshot: discover-a-day-assistant -->

Comment l’assistant obtient ses droits : [L’assistant : l’IA avec vos droits](/fr/discover/how-it-works/assistant/).

## Soir : Ravi clôt la journée

Ravi s’occupe des comptes, des rôles et de l’authentification. Il ne travaille pas dans la location. Facet lui présente donc une autre vue.

Avant de partir, il ouvre la piste d’audit. Elle a enregistré la réservation de Tom et son action **Confirmer**, les sorties de matériel de Lucía et l’ajout de sa photo au ticket de réparation, ainsi que toutes les connexions entre-temps. Chaque entrée identifie la personne et l’app concernées. Au printemps suivant, si un auditeur demande qui a modifié une réservation et quand, une recherche suffit.

<!-- screenshot: discover-a-day-audit -->

Pour comprendre le modèle : [Sécurité et gouvernance](/fr/discover/security/). Pour la procédure quotidienne : [Voir qui a fait quoi](/fr/admin/history/audit/).

## Ce que cette journée montre

- Chaque secteur d’activité a son propre domaine, avec ses types d’enregistrements et ses règles.
- Les rôles déterminent ce que chaque personne voit dans l’espace de travail et les apps, ainsi que les données auxquelles l’assistant peut accéder.
- Les apps se connectent via Facet et sont limitées par les droits de leur utilisateur.
- L’assistant agit avec votre rôle et ses modifications portent votre nom.
- Chaque modification est enregistrée et l’historique survit à chaque app.

Ce scénario est fictif. Vous pouvez charger ces données d’exemple sur une instance de test et refaire cette journée. [Votre première heure](/fr/build/first-hour/) explique comment.

## Voir aussi

- [Pourquoi Facet](/fr/discover/why-facet/) — les problèmes que Facet résout.
- [Vue d’ensemble](/fr/discover/how-it-works/) — les cinq éléments, une page chacun.
- [Facet est-il fait pour vous ?](/fr/discover/is-it-right-for-you/) — les limites, sans détour.
- [Votre première heure](/fr/build/first-hour/) — chargez l’exemple Brightwater et refaites cette journée.
