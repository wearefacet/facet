---
title: Schéma de définition de doctype
description: "Le schéma JSON d’une définition de doctype : champs, actions, périmètres et composition."
audience: [author, developer]
features: [DOM-03]
type: reference
sidebar:
  order: 10
verified_at: 008dd880
---

> Généré depuis `src/doctype` par `make gen-docs-doctype-schema`. Ne modifiez pas ce fichier à la main.

Vous modifiez une définition de doctype — dans le Builder, dans un bundle ou via l’API — et vous devez connaître les clés exactes acceptées par le parseur. Cette page présente le schéma JSON d’une définition, les tables de clés et les règles que le schéma ne peut pas exprimer. Le guide [Concevoir des doctypes](/fr/build/model/data/design-doctypes/) explique comment modéliser un domaine ; cette page en donne la grammaire exhaustive.

Une définition de doctype est le document JSON qui décrit un doctype. Le parseur sous `src/doctype/` accepte exactement les clés ci-dessous et refuse toute autre clé avec une erreur 422. Les définitions peuvent aussi être écrites en YAML ; le chargeur les convertit dans la même grammaire JSON.

## Clés de premier niveau

| Clé | Type | Obligatoire | Objectif |
| --- | --- | --- | --- |
| `doctype` | string | oui | Nom de type en CamelCase, par exemple WorkOrder. |
| `domain` | string | oui | Domaine de rattachement. Minuscules avec des tirets ; un domaine brouillon peut porter le préfixe `_`. |
| `schema_version` | integer | non | Version des changements incompatibles, minimum 1. Elle déclenche la migration paresseuse à la lecture. Valeur par défaut : 1. |
| `aggregate_root` | boolean | non | Vrai pour une racine d’agrégat. Valeur par défaut : false. |
| `member_of` | string | non | Doctype parent en CamelCase lorsque ce type est un enfant de composition. |
| `description` | string | non | Ce que le doctype représente. |
| `label` | string | non | Libellé affiché par l’interface. À défaut, le nom du doctype. |
| `icon` | string | non | Identifiant d’icône Lucide. À défaut, le losange par défaut. |
| `color` | string | non | Couleur d’accentuation CSS en hexadécimal, par exemple #1565C0. |
| `plural_label` | string | non | Libellé pluriel pour les aperçus de consentement et les extraits de code client. |
| `sensitive` | boolean | non | Met en évidence les grants de ce doctype dans l’éditeur de permissions et l’aperçu de consentement. |
| `nav_visible` | boolean | non | Affiche un enfant de composition dans la barre latérale comme entrée de premier niveau. |
| `fields` | object | non | Définitions des champs, avec le nom du champ comme clé. |
| `actions` | object | non | Actions nommées, avec le nom de l’action comme clé. Chaque action correspond à une fonction Lua exportée. |
| `children` | object | non | Enfants de composition indexés par nom de relation. Chaque enfant est stocké dans une ligne de projection distincte. |
| `sidecar` | boolean | non | Vrai pour un doctype de pièce jointe géré par le système dans le domaine core. |
| `sidecars` | object | non | Pièces jointes sidecar d’un doctype hôte, avec le segment de route comme clé. |
| `surface` | string | non | Identifiant de surface personnalisée sur un doctype sidecar. Le frontend le résout avec son registre de surfaces. |
| `search` | string | non | Modèle Jinja2 qui alimente le corpus de recherche par trigrammes lors d’une mutation. |
| `display_name` | string | non | Modèle Jinja2 qui définit le libellé d’affichage de la projection lors d’une mutation. |
| `migrations` | object | non | Version du schéma source associée au nom d’une fonction de migration Lua. |
| `script` | string | non | Source du script Lua avec les hooks de cycle de vie, les actions et les migrations. |
| `scopes` | object | non | Prédicats nommés sur les champs du doctype lui-même. Les permissions les référencent sous la forme $name. |
| `identifier` | object | non | Configuration de l’identifiant séquentiel. En son absence, les ID de document sont des ULIDs. |

## Schéma JSON

Le schéma exprime les ensembles de clés, les clés obligatoires, les motifs et les énumérations que le code applique. Les règles qu’il ne peut pas exprimer sont listées ensuite.

```json
{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "title": "Facet doctype definition",
  "type": "object",
  "additionalProperties": false,
  "required": [
    "doctype",
    "domain"
  ],
  "properties": {
    "doctype": {
      "type": "string",
      "pattern": "^[A-Z][a-zA-Z0-9]*$"
    },
    "domain": {
      "type": "string",
      "pattern": "^[a-z_][a-z0-9_\\-]*$"
    },
    "schema_version": {
      "type": "integer",
      "minimum": 1
    },
    "aggregate_root": {
      "type": "boolean"
    },
    "member_of": {
      "type": "string",
      "pattern": "^[A-Z][a-zA-Z0-9]*$"
    },
    "description": {
      "type": "string"
    },
    "label": {
      "type": "string"
    },
    "icon": {
      "type": "string"
    },
    "color": {
      "type": "string"
    },
    "plural_label": {
      "type": "string"
    },
    "sensitive": {
      "type": "boolean"
    },
    "nav_visible": {
      "type": "boolean"
    },
    "fields": {
      "type": "object",
      "additionalProperties": {
        "$ref": "#/$defs/field"
      }
    },
    "actions": {
      "type": "object",
      "propertyNames": {
        "not": {
          "enum": [
            "create",
            "delete",
            "history",
            "migrate",
            "rollback",
            "snapshot",
            "update",
            "validate"
          ]
        }
      },
      "additionalProperties": {
        "$ref": "#/$defs/action"
      }
    },
    "children": {
      "type": "object",
      "additionalProperties": {
        "$ref": "#/$defs/childrenEntry"
      }
    },
    "sidecar": {
      "type": "boolean"
    },
    "sidecars": {
      "type": "object",
      "additionalProperties": {
        "$ref": "#/$defs/sidecarRef"
      }
    },
    "surface": {
      "type": "string"
    },
    "search": {
      "type": "string"
    },
    "display_name": {
      "type": "string"
    },
    "migrations": {
      "type": "object",
      "additionalProperties": {
        "type": "string"
      }
    },
    "script": {
      "type": "string"
    },
    "scopes": {
      "type": "object",
      "additionalProperties": {
        "$ref": "#/$defs/scope"
      }
    },
    "identifier": {
      "$ref": "#/$defs/identifier"
    }
  },
  "$defs": {
    "field": {
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "type": {
          "enum": [
            "any",
            "array",
            "boolean",
            "color",
            "data",
            "date",
            "dateperiod",
            "datetime",
            "dictionary",
            "duration",
            "enum",
            "file",
            "integer",
            "longtext",
            "money",
            "object",
            "period",
            "phone",
            "reference",
            "secret",
            "string",
            "url"
          ]
        },
        "values": {
          "oneOf": [
            {
              "type": "array",
              "items": {
                "oneOf": [
                  {
                    "$ref": "#/$defs/enumValue"
                  },
                  {
                    "type": "string",
                    "minLength": 1
                  }
                ]
              }
            },
            {
              "$ref": "#/$defs/field"
            }
          ]
        },
        "items": {
          "$ref": "#/$defs/field"
        },
        "properties": {
          "type": "object",
          "additionalProperties": {
            "$ref": "#/$defs/field"
          }
        },
        "doctype": {
          "type": "string"
        },
        "required": {
          "type": "boolean"
        },
        "unique": {
          "type": "boolean"
        },
        "default": {},
        "min": {
          "type": "integer"
        },
        "max": {
          "type": "integer"
        },
        "collection": {
          "type": "boolean"
        },
        "compute": {
          "type": "string"
        },
        "compute_when": {
          "type": "array",
          "items": {
            "type": "string"
          }
        },
        "replicate": {
          "$ref": "#/$defs/replicate"
        },
        "on_source_delete": {
          "enum": [
            "keep",
            "unset"
          ]
        },
        "accept": {
          "type": "array",
          "items": {
            "type": "string"
          }
        },
        "title": {
          "type": "string"
        },
        "description": {
          "type": "string"
        },
        "write_only": {
          "type": "boolean"
        },
        "read_only": {
          "type": "boolean"
        },
        "owned": {
          "type": "boolean"
        },
        "filter": {
          "type": "object"
        },
        "dangling": {
          "type": "boolean"
        },
        "tags": {
          "type": "array",
          "items": {
            "type": "string"
          }
        },
        "pattern": {
          "type": "string"
        },
        "pattern_flags": {
          "type": "string"
        },
        "mode": {
          "type": "string"
        },
        "ttl_seconds": {
          "type": "integer"
        },
        "filters": {
          "type": "array",
          "items": {
            "enum": [
              "comparison",
              "currency",
              "equality",
              "interval",
              "membership",
              "text_search"
            ]
          }
        },
        "currency": {
          "type": "string"
        },
        "precision": {
          "type": "integer"
        },
        "operators": {
          "type": "array",
          "items": {
            "type": "string"
          }
        }
      }
    },
    "enumValue": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "key"
      ],
      "properties": {
        "key": {
          "type": "string",
          "minLength": 1
        },
        "label": {
          "type": "string"
        },
        "color": {
          "type": "string"
        }
      }
    },
    "action": {
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "args": {
          "type": "object",
          "additionalProperties": {
            "$ref": "#/$defs/actionArg"
          }
        },
        "event_name": {
          "type": "string",
          "pattern": "^[a-z][a-z0-9_]*$"
        },
        "description": {
          "type": "string"
        },
        "states": {
          "type": "object",
          "minProperties": 1,
          "additionalProperties": {
            "type": "array",
            "minItems": 1,
            "items": {
              "type": "string",
              "minLength": 1
            }
          }
        }
      }
    },
    "actionArg": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "type"
      ],
      "properties": {
        "type": {
          "enum": [
            "any",
            "array",
            "boolean",
            "color",
            "data",
            "date",
            "dateperiod",
            "datetime",
            "dictionary",
            "duration",
            "enum",
            "file",
            "integer",
            "longtext",
            "money",
            "object",
            "period",
            "phone",
            "reference",
            "secret",
            "string",
            "url"
          ]
        },
        "required": {
          "type": "boolean"
        },
        "default": {},
        "values": {
          "type": "array",
          "items": {
            "type": "string"
          }
        },
        "min": {
          "type": "integer"
        },
        "max": {
          "type": "integer"
        },
        "doctype": {
          "type": "string"
        },
        "collection": {
          "type": "boolean"
        }
      }
    },
    "childrenEntry": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "doctype"
      ],
      "properties": {
        "doctype": {
          "type": "string",
          "pattern": "^[A-Z][a-zA-Z0-9]*$"
        },
        "collection": {
          "type": "boolean"
        },
        "description": {
          "type": "string"
        }
      }
    },
    "sidecarRef": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "doctype"
      ],
      "properties": {
        "doctype": {
          "type": "string",
          "pattern": "\\."
        },
        "column": {
          "type": "string"
        },
        "order": {
          "type": "integer"
        },
        "label": {
          "type": "string"
        }
      }
    },
    "scope": {
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "description": {
          "type": "string"
        },
        "where": {
          "type": "object",
          "additionalProperties": {
            "oneOf": [
              {
                "type": "string"
              },
              {
                "type": "number"
              },
              {
                "type": "boolean"
              }
            ]
          }
        }
      }
    },
    "replicate": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "field",
        "via"
      ],
      "properties": {
        "via": {
          "type": "string",
          "minLength": 1
        },
        "field": {
          "type": "string",
          "minLength": 1
        }
      }
    },
    "identifier": {
      "type": "object",
      "additionalProperties": false,
      "required": [
        "template"
      ],
      "properties": {
        "template": {
          "type": "string",
          "minLength": 1
        },
        "genonly": {
          "type": "boolean"
        }
      }
    }
  }
}
```

## Règles que le schéma ne peut pas exprimer

| Règle | Ce que le validateur applique | Code |
| --- | --- | --- |
| Noms d’action réservés | Une action ne peut pas utiliser l’un des noms réservés : create, delete, history, migrate, rollback, snapshot, update, validate. | `doctype_definition.cr, validation.cr` |
| Collision entre les noms d’action et les relations enfants | Un nom d’action ne peut pas être identique à un nom de relation enfant. | `validation.cr (validate_actions)` |
| Actions et migrations : script obligatoire | Les actions ou migrations déclarées sans script sont refusées. | `validation.cr (validate_script)` |
| Paire d’agrégation | `aggregate_root: true` contredit `member_of`. Un doctype est soit une racine, soit un membre. | `validation.cr (validate_aggregation)` |
| Clés `compute` réservées au type `data` | `compute` et `compute_when` sont refusés pour tous les types de champs sauf `data` (les champs `secret` reçoivent un message spécifique). | `validation.cr (validate_compute_field_type)` |
| Déclencheurs `compute_when` | Chaque déclencheur doit nommer un champ du doctype ou une relation enfant. | `validation.cr (validate_compute_when)` |
| Cohérence des champs répliqués | `on_source_delete` s’applique uniquement à un champ qui porte `replicate` ; sa valeur doit être keep ou unset ; une réplique ne peut pas être calculée, obligatoire ou unique ; le champ `via` doit exister et être un champ de référence. | `validation.cr (validate_replicate_schema)` |
| Placement des secrets | Une feuille de type `secret` est autorisée uniquement au premier niveau et dans les propriétés d’objet, jamais dans les tableaux ou les dictionnaires. Une racine de type `secret` ne doit pas apparaître dans les modèles `search` ou `display_name`. `secret` ne peut pas servir de type d’argument d’action. | `validation.cr (validate_secret_fields)` |
| Racines des modèles | Chaque variable racine de `search` et `display_name` doit être un champ déclaré ou une variable réservée : `content` toujours, `display_name` uniquement dans les modèles `search`. Un modèle `display_name` ne doit pas référencer la colonne `display_name`. | `validation.cr (validate_template)` |
| Noms de champ réservés | Un champ ne peut pas utiliser l’un des noms réservés : created_at, created_by, deleted_at, display_name, id, last_updated_by, links, parent_id, search, state, updated_at, version. | `validation.cr (RESERVED_FIELD_NAMES)` |
| Forme des noms de champ | Un nom de champ utilise `lower_case_with_underscores` ou `camelCase`. | `validation.cr (validate_field_names)` |
| `read_only` et `write_only` | Les deux indicateurs ne peuvent pas être actifs ensemble sur un champ. | `validation.cr (validate_field_names)` |
| Matrice des capacités de filtre | Une capacité de filtre déclarée doit être valide pour le type de champ : `equality`, `comparison`, `text_search`, `interval`, `membership` et `currency` couvrent chacune son propre ensemble de types. | `validation.cr (validate_field_filters), filter_capability.cr` |
| Forme d’un sidecar | Un doctype sidecar se trouve dans le domaine `core` et porte un champ de référence vers la cible, obligatoire, en `read_only` et sans valeur par défaut. `surface` n’a de sens qu’avec `sidecar: true` et doit être un identifiant en minuscules. | `validation.cr (validate_sidecar, validate_sidecar_surface)` |
| Segments `sidecars` | Un segment `sidecars` est un identifiant en minuscules. Il ne doit entrer en collision avec aucune clé `children` et doit nommer une colonne non vide. | `validation.cr (validate_sidecars_keys)` |
| Cibles `children` | Un doctype `children` est un nom CamelCase simple dans le même domaine. Un préfixe de domaine est refusé. | `validation.cr (validate_children)` |
| Domaines brouillons et domaines réels | La forme de domaine préfixée par `_` est valide uniquement dans les domaines brouillons. Un domaine réel ne peut pas commencer par un chiffre ni contenir `_`. | `validation.cr (validate_domain_name, validate_domain_name_draft)` |
| Lacunes de migration | Lors d’une mise à jour, chaque version inférieure à `schema_version` nécessite une entrée `migrations` dont le nom de fonction n’est pas vide ; les clés de version sont des entiers inférieurs à `schema_version`. | `validation.cr (validate_migrations)` |
| Modèle `identifier` | Le générateur de séquences doit accepter `identifier.template` : variables valides, au moins un groupe `#`, et une largeur de groupe dans les limites. | `validation.cr (validate_identifier)` |
| Texte vide absent | Une clé de texte facultative interprète une chaîne vide comme absente. Aucun consommateur ne prend en charge `""` séparément de `nil`. | `doctype_definition.cr (optional_string)` |
| Ensembles de clés fermés | Chaque niveau d’objet refuse les clés inconnues avec une erreur 422. Les ensembles sont les constantes `KNOWN_KEYS` à partir desquelles cette page est générée. | `doctype_definition.cr, field_definition.cr, action_definition.cr, children_definition.cr, sidecar_ref.cr, named_scope.cr, replicate_config.cr` |
| Membre `operators` dérivé | `operators` sur un champ est accepté en lecture et recalculé à partir de `filters`. Il n’est jamais stocké. | `field_definition.cr` |

## Voir aussi

- [Concevoir des doctypes](/fr/build/model/data/design-doctypes/) — comment modéliser un domaine avec ces clés.
- [Faire évoluer un schéma](/fr/build/model/change-a-live-domain/) — versions du schéma et migrations.
- [Composition parent-enfant](/fr/build/model/relations/parent-child/) — la paire `children` et `member_of`.
