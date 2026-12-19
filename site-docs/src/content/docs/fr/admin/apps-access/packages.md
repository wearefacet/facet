---
title: Installer des paquets
description: Installez un .facet-pkg d’un éditeur via marketplace/CLI, mettez-le à jour dès une nouvelle version et lisez l’avertissement sur les données avant son retrait.
type: how-to
audience: [admin, operator]
features: [PKG-01, PKG-02, PKG-03, PKG-04, PKG-05, PKG-06, PKG-07, PKG-08, PKG-09]
verified_at: db625a00
sidebar:
  order: 2
---

Un éditeur propose à Brightwater un CRM : deux domaines, leurs doctypes et
vues, un ensemble de modèles de rôles, une app de tableau de bord, et des
données de départ. Le tout arrive dans un fichier `.facet-pkg`. Ravi ouvre
le marketplace, lit la page du paquet, relit le plan, confirme — et le CRM
arrive complet, en une transaction, sous les noms de domaines qu’il choisit.

Un **paquet** regroupe des domaines entiers, des modèles de rôles, des apps
et des données de départ dans une archive signée. Le **marketplace**, à
**Configurer → Packages → Marketplace**, parcourt le catalogue d’un éditeur
et permet l’installation. La CLI fait le même travail depuis un terminal, et
reste la voie des opérateurs. Chaque installation est une transaction : un
paquet refusé laisse l’instance intacte.

## Quand l’utiliser

- Un éditeur livre une famille de domaines sous forme de paquet, et vous
  préférez installer plutôt que construire à la main.
- Un paquet installé a publié une nouvelle version, et vous devez
  l’appliquer.
- Un paquet ne vous sert plus, et vous devez le retirer proprement.

## Avant de commencer

- **Les clés.** Installer demande create sur `core.Domain` et create sur
  `iam.RoleTemplate` ; un paquet qui livre des apps demande aussi create sur
  `app.App`. Désinstaller demande delete sur `core.Domain` et
  `iam.RoleTemplate`. Chaque refus nomme la clé manquante.
- **La confiance.** L’instance vérifie la signature détachée Ed25519 de
  chaque archive. Elle fait confiance à la clé intégrée à la version, plus
  les clés PEM que l’opérateur liste sous `packages.trusted_keys` dans la
  configuration. La CLI accepte `--allow-unsigned` pour les paquets de
  développement ; l’interface web ne saute jamais la vérification.
- **Le registre.** Toute la surface demande `packages.registry_url` dans la
  configuration. Sans lui, la section Packages n’existe pas : l’entrée reste
  hors de Configurer, une URL tapée à la main répond `404`, et les routes
  de l’API refusent de la même façon. Posez l’URL pour allumer le
  marketplace.

## Étapes

### 1. Trouver le paquet

Ouvrez **Configurer → Packages → Marketplace**. L’onglet **Parcourir** liste les
cartes du catalogue ; la recherche porte sur le nom, le titre, le résumé et
l’éditeur, et un token `#tag` filtre par étiquette. Chaque carte montre la
pastille de revue — **Vérifié** pour un éditeur relu, **Communauté**
sinon — la dernière version, la licence, et une pastille de statut quand le
paquet est déjà installé.

Ouvrez une carte pour la page de détail : le README, la liste des versions,
les capacités qu’un plan à blanc rapporte, les prérequis, et les notes de
licence et d’éditeur.

### 2. Installer

Choisissez **Installer {version}**. La fenêtre présente le plan avant toute
installation :

- La **carte des domaines** — chaque domaine que le paquet fournit, et le
  nom cible où il atterrit. Modifiez la cible quand votre instance utilise
  déjà le nom ; un nom qu’un domaine réel porte refuse avec `409`.
- Les **rôles suggérés** — des rôles composés, construits depuis les
  modèles du paquet. Cochez ceux dont vos personnes ont besoin.
- Les modèles, apps et lignes de données de départ que le paquet porte.

Confirmez, et l’installation tourne comme tâche de fond. La fenêtre
interroge le statut jusqu’au rapport des compteurs ; un échec rapporte le
refus du serveur. Quand la tâche finit, vous recevez aussi une notification
qui pointe vers l’enregistrement du paquet.

La forme CLI de la même installation :

```sh
facet package:install ./crm-b2b-1.2.0.facet-pkg --into crm=crm2 --roles sales_rep
```

La CLI affiche l’écran de plan, installe, puis affiche le résumé. C’est la
voie synchrone des opérateurs — utile pour les installations scriptées ou
sans tête.

Ce qu’une installation pose :

| Surface | Ce qui se passe |
| --- | --- |
| Domaines | Chaque bundle de domaine s’importe à neuf sous son nom cible — une installation ne fusionne jamais dans un domaine réel. |
| Modèles de rôles | Posés avec une lignée `source` qui nomme le paquet et la version ; un nom qu’un modèle écrit à la main détient refuse avec `422`. |
| Rôles suggérés | Créés comme rôles composés, à partir des modèles du paquet. |
| Apps | Enregistrées actives avec un premier déploiement ; le `host` reste vide, à vous d’affecter. |
| Données de départ | Les lignes de référence passent par les mêmes portes qu’un import de bundle de domaine. |
| L’enregistrement | Un document `core.InstalledPackage` : version, éditeur, carte des domaines, et une empreinte par surface installée. |

### 3. Mettre à niveau

Quand le catalogue tient une version plus récente d’un paquet installé,
l’onglet **Mises à jour** la liste. La carte montre
**Mettre à jour vers {version}**. Choisissez **Mettre à jour le package**, et
la fenêtre montre le plan simulé :

- Le passage de version, et la plus vieille version depuis laquelle cette
  version se met à niveau.
- La section **Surfaces personnalisées** — chaque surface modifiée à la main depuis
  l’installation. Toute la mise à niveau refuse avec `409` tant qu’il y a de
  la dérive ; confirmez le choix partiel et les surfaces dérivées gardent
  leurs modifications pendant que le reste se met à niveau, et
  l’enregistrement arrive `partially_upgraded`.
- **Impact sur les modèles de rôle** — pour chaque rôle touché, les lignes et
  étiquettes que le nouveau contenu ajoute ou retire, et si un rôle s’élargit.
- Les doctypes que la version ne porte plus, en avertissements — jamais
  supprimés.

```sh
facet package:upgrade ./crm-b2b-1.3.0.facet-pkg --allow-partial
```

### 4. Désinstaller

Choisissez **Désinstaller le package** sur un paquet installé. La fenêtre
liste ce que la désinstallation retire, et demande une confirmation explicite
d’abord — parce que le retrait est destructeur :

- Les domaines du paquet sont **supprimés avec leurs données**. Exportez
  tout domaine dont vous pourriez avoir besoin avant de confirmer.
- Les modèles de rôles du paquet sont détachés puis supprimés ; les rôles
  qui les suivaient deviennent personnalisés et gardent leurs droits.
- Les apps du paquet sont désactivées — déploiements et historique d’appels
  restent.
- L’enregistrement reste, marqué `uninstalled`, pour que la piste d’audit
  montre ce qui fut installé et quand. Réinstaller le même paquet le
  réutilise.

La désinstallation refuse avec `409` tant qu’un brouillon issu de l’un des
domaines du paquet est ouvert.

```sh
facet package:uninstall crm-b2b
```

## Fabriquer votre propre paquet

Un paquet part d’un répertoire source : un manifeste `package.yml`, un
dossier `domains/` de bundles de domaine v2, les dossiers `role_templates/`,
`apps/` et `seed/`, les descripteurs `roles/`, et un fichier `CHECKSUMS`
généré. Construisez et signez avec la CLI :

```sh
facet package:build ./crm-b2b --output ./crm-b2b-1.2.0.facet-pkg
facet package:sign ./crm-b2b-1.2.0.facet-pkg --key ./vendor-private.pem
```

Le manifeste nomme le paquet, borne la plage de Facet compatible
(`facet:`), liste ce qu’il fournit et exige, et déclare la plus vieille
version depuis laquelle la version se met à niveau (`migrates_from:`). La
construction valide le manifeste et les références croisées, prépare un
arbre propre, et écrit les sommes de contrôle. Voir
[la référence CLI](/fr/reference/cli-facet/) pour chaque commande
`package:*`.

## Dépannage

### L’installation répond `413`

L’archive dépasse le plafond de téléversement — `packages.max_bytes`,
250 Mo par défaut.

### L’installation répond `409` sur un nom de domaine

Un domaine réel porte déjà le nom cible. Posez une autre cible dans le
plan, ou passez `--into provided=target` à la CLI.

### L’installation répond `409` pour le paquet

Une installation active du paquet existe déjà. Mettez-la à niveau plutôt ;
le même nom de paquet ne s’installe qu’une fois. Un enregistrement
`uninstalled` se réinstalle sans problème.

### L’installation répond `422` sur la plage Facet

Le paquet déclare une plage `facet:` que cette construction ne satisfait
pas. Demandez à l’éditeur une version qui va avec la vôtre, ou mettez votre
instance à niveau.

### L’installation répond `422` sur un nom de modèle

Un modèle de rôle écrit à la main détient déjà le nom. Renommez le vôtre ou
demandez à l’éditeur de renommer le sien — les modèles d’un paquet
n’écrasent jamais.

### La mise à niveau répond `409` sur la dérive

Des surfaces furent modifiées à la main depuis l’installation. Confirmez la
mise à niveau partielle pour garder les modifications, ou annulez les
modifications à la main et mettez à niveau en entier.

### Le marketplace n’affiche aucun catalogue

La récupération du registre a échoué. (Une instance sans
`packages.registry_url` n’a pas de section Packages du tout — l’entrée
reste hors de Configurer et une URL tapée à la main répond `404`.) La liste
installée et le téléversement continuent de fonctionner ;
demandez à l’opérateur de vérifier l’URL du registre.

## Voir aussi

- [Composer ses rôles avec des modèles](/fr/admin/people/role-templates/) — les modèles qu’un paquet pose et les rôles composés depuis eux.
- [Le périmètre des apps (grants)](/fr/admin/apps-access/app-grants/) — les droits qu’une app de paquet porte.
- [Déplacer des domaines avec des bundles](/fr/build/model/bundles/) — l’étape `domain:export` à faire avant une désinstallation.
- Les internes sur GitHub :
  [packages.md](https://github.com/wearefacet/facet/blob/master/doc/backend/packages.md),
  [portable-domains.md](https://github.com/wearefacet/facet/blob/master/doc/backend/portable-domains.md).
