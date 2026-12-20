---
title: Schéma du modèle DVT
description: "Le schéma JSON d’un modèle DocumentView (DVT)."
audience: [author, developer]
features: [DOM-22]
type: reference
sidebar:
  order: 11
verified_at: 008dd880
---

> Généré depuis `src/doctype/view_template_validator.cr` par `make gen-docs-dvt-schema`. Ne modifiez pas ce fichier à la main.

Vous modifiez la page détail d’un document — son en-tête, ses onglets, ses champs et ses tables de relations — sous la forme d’un arbre de modèle JSON. Cette page présente le schéma des types de nœuds parcouru par le validateur, avec les propriétés obligatoires de chaque nœud. Le guide [Modèles de vue](/fr/build/model/views/document-pages/) explique comment construire une page détail ; cette page en donne la grammaire exhaustive des nœuds.

Un modèle DocumentView (DVT) est un arbre JSON stocké sur le champ `template` d’un document `core.DocumentView`. Le validateur sous `src/doctype/` parcourt l’arbre pendant la modification du modèle. Il signale une erreur lorsqu’une propriété obligatoire manque ou que la forme est incorrecte. Il émet un avertissement lorsqu’un nœud peut s’afficher, mais avec un rendu dégradé.

## Types de nœuds

Chaque nœud est un objet avec un discriminant `type`. Un type de nœud que le validateur ne connaît pas provoque un avertissement ; le frontend n’affiche rien pour ce nœud.

| Type de nœud | Famille | Propriétés obligatoires |
| --- | --- | --- |
| `action` | affichage | `action`, `label` |
| `array` | conteneur | `children`, `field` |
| `capsule` | affichage | `value` |
| `col` | conteneur | `children` |
| `dict` | conteneur | `children`, `field` |
| `email` | affichage | `href`, `label` |
| `field` | affichage | `value` |
| `grid` | conteneur | `children`, `layout` |
| `header` | affichage | — |
| `hr` | affichage | — |
| `if` | conteneur | `children`, `field` |
| `image` | affichage | `src` |
| `image-artifact` | affichage | `field` |
| `input` | entrée | `field` |
| `input-color` | entrée | `field`, `label` |
| `input-date` | entrée | `field`, `label` |
| `input-dateperiod` | entrée | `field`, `label` |
| `input-datetime` | entrée | `field`, `label` |
| `input-file` | entrée | `field`, `label` |
| `input-list` | entrée | `field`, `label` |
| `input-longtext` | entrée | `field`, `label` |
| `input-money` | entrée | `field`, `label` |
| `input-period` | entrée | `field`, `label` |
| `input-reference` | entrée | `field`, `label` |
| `input-secret` | entrée | `field`, `label` |
| `input-select` | entrée | `field`, `label`, `options` |
| `input-text` | entrée | `field`, `label` |
| `input-toggle` | entrée | `field`, `label` |
| `label` | affichage | `value` |
| `link` | affichage | `href`, `label` |
| `markdown` | affichage | `field` |
| `object` | conteneur | `children`, `field` |
| `record-meta` | affichage | — |
| `relation` | affichage | `doctype`, `label`, `source` |
| `row` | conteneur | `children`, `layout` |
| `section` | conteneur | `children`, `label` |
| `sidebar` | conteneur | `children` |
| `tabs` | conteneur | `tabs` |
| `title` | affichage | `value` |

## Clés du modèle

| Clé | Type | Obligatoire sur | Objectif |
| --- | --- | --- | --- |
| `type` | string | chaque nœud | Discriminant du nœud. Le frontend utilise ce discriminant pour choisir le rendu. |
| `field` | string | object, if, array, dict, image-artifact, markdown, input, input-* | Champ lié. Les nœuds d’entrée y écrivent ; les enveloppes limitent la portée de leurs enfants à ce champ. |
| `children` | array of nodes | conteneurs | Nœuds enfants. Le validateur les parcourt récursivement. |
| `else` | array of nodes | — (facultatif sur if) | Branche qu’un nœud `if` affiche lorsque la condition est fausse. |
| `tabs` | array of tab entries | tabs | Descripteurs d’onglet : objets avec un `label` et des `children`. |
| `label` | string | input-* (sauf input), relation, section, action | Texte visible du contrôle, de la relation, de la section ou du bouton. |
| `value` | string | label, field, title, capsule | Texte littéral ou valeur liée que le nœud affiche. |
| `layout` | string | grid, row | Instruction de mise en page. Sur un nœud `array`, la valeur facultative est inline ou stack. |
| `src` | string | image | URL de l’image. Elle prend en charge l’interpolation `$field`. |
| `href` | string | link, email | Cible du lien. Elle prend en charge l’interpolation `$field`. |
| `options` | array of {value, label} | input-select | Ensemble fermé des choix du sélecteur. |
| `source` | object | relation | Mode de requête de la relation : `kind` vaut `children` avec `rel`, ou `kind` vaut `filter` avec `field`. |
| `doctype` | string | relation | Doctype cible qualifié de la relation. |
| `view` | string | — (facultatif sur relation) | Rendu de la relation : capsule, inline, table. Le frontend utilise `capsule` par défaut. |
| `editable` | boolean | — (facultatif sur relation et columns) | Option de modification en ligne. Seule une source `children` peut la porter. |
| `columns` | array of {key, editable?} | — (facultatif sur relation) | Colonnes de table pour la relation. Chaque colonne nécessite une clé `key` non vide. |
| `action` | string | action | Action de doctype nommée que le bouton exécute. |
| `variant` | string | — (facultatif sur action) | Style du bouton : `primary`, `secondary` (par défaut) ou `danger`. Une valeur inconnue déclenche un avertissement ; `secondary` est alors utilisé. |
| `confirm` | string | — (facultatif sur action) | Texte de confirmation affiché avant l’exécution de l’action. |

## Schéma JSON

Le schéma exprime le contrat structurel que le validateur applique : le discriminant, les propriétés obligatoires par type avec leurs formes, et les entrées de relation, d’onglet, d’option et de colonne. Le schéma applique exactement les mêmes contraintes que le validateur — rien de plus, rien de moins.

```json
{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "title": "Facet DocumentView template (DVT)",
  "$ref": "#/$defs/node",
  "$defs": {
    "node": {
      "type": "object",
      "required": [
        "type"
      ],
      "properties": {
        "type": {
          "type": "string",
          "minLength": 1
        },
        "field": {
          "type": "string"
        },
        "children": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/node"
          }
        },
        "else": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/node"
          }
        },
        "tabs": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/tab"
          }
        },
        "label": {
          "type": "string"
        },
        "value": {
          "type": "string"
        },
        "layout": {
          "type": "string"
        },
        "src": {
          "type": "string"
        },
        "href": {
          "type": "string"
        },
        "options": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/option"
          }
        },
        "source": {
          "$ref": "#/$defs/relationSource"
        },
        "doctype": {
          "type": "string"
        },
        "view": {
          "enum": [
            "capsule",
            "inline",
            "table"
          ]
        },
        "editable": {
          "type": "boolean"
        },
        "columns": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/relationColumn"
          }
        }
      },
      "allOf": [
        {
          "if": {
            "properties": {
              "type": {
                "const": "action"
              }
            }
          },
          "then": {
            "required": [
              "action",
              "label"
            ],
            "properties": {
              "action": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "array"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "children"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              },
              "layout": {
                "enum": [
                  "inline",
                  "stack"
                ]
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "capsule"
              }
            }
          },
          "then": {
            "required": [
              "value"
            ],
            "properties": {
              "value": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "col"
              }
            }
          },
          "then": {
            "required": [
              "children"
            ],
            "properties": {
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "dict"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "children"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "email"
              }
            }
          },
          "then": {
            "required": [
              "href",
              "label"
            ],
            "properties": {
              "href": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "field"
              }
            }
          },
          "then": {
            "required": [
              "value"
            ],
            "properties": {
              "value": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "grid"
              }
            }
          },
          "then": {
            "required": [
              "layout",
              "children"
            ],
            "properties": {
              "layout": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "header"
              }
            }
          },
          "then": {
            "required": [],
            "properties": {}
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "hr"
              }
            }
          },
          "then": {
            "required": [],
            "properties": {}
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "if"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "children"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "image"
              }
            }
          },
          "then": {
            "required": [
              "src"
            ],
            "properties": {
              "src": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "image-artifact"
              }
            }
          },
          "then": {
            "required": [
              "field"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input"
              }
            }
          },
          "then": {
            "required": [
              "field"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-color"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-date"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-dateperiod"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-datetime"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-file"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-list"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-longtext"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-money"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-period"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-reference"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-secret"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-select"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label",
              "options"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              },
              "options": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-text"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "input-toggle"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "label"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "label"
              }
            }
          },
          "then": {
            "required": [
              "value"
            ],
            "properties": {
              "value": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "link"
              }
            }
          },
          "then": {
            "required": [
              "href",
              "label"
            ],
            "properties": {
              "href": {
                "type": "string",
                "minLength": 1
              },
              "label": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "markdown"
              }
            }
          },
          "then": {
            "required": [
              "field"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "object"
              }
            }
          },
          "then": {
            "required": [
              "field",
              "children"
            ],
            "properties": {
              "field": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "record-meta"
              }
            }
          },
          "then": {
            "required": [],
            "properties": {}
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "relation"
              }
            }
          },
          "then": {
            "required": [
              "label",
              "doctype",
              "source"
            ],
            "properties": {
              "label": {
                "type": "string",
                "minLength": 1
              },
              "doctype": {
                "type": "string",
                "minLength": 1
              },
              "source": {
                "type": "object"
              },
              "view": {
                "enum": [
                  "capsule",
                  "inline",
                  "table"
                ]
              },
              "editable": {
                "type": "boolean"
              },
              "columns": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "row"
              }
            }
          },
          "then": {
            "required": [
              "layout",
              "children"
            ],
            "properties": {
              "layout": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "section"
              }
            }
          },
          "then": {
            "required": [
              "label",
              "children"
            ],
            "properties": {
              "label": {
                "type": "string",
                "minLength": 1
              },
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "sidebar"
              }
            }
          },
          "then": {
            "required": [
              "children"
            ],
            "properties": {
              "children": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "tabs"
              }
            }
          },
          "then": {
            "required": [
              "tabs"
            ],
            "properties": {
              "tabs": {
                "type": "array"
              }
            }
          }
        },
        {
          "if": {
            "properties": {
              "type": {
                "const": "title"
              }
            }
          },
          "then": {
            "required": [
              "value"
            ],
            "properties": {
              "value": {
                "type": "string",
                "minLength": 1
              }
            }
          }
        }
      ]
    },
    "tab": {
      "type": "object",
      "required": [
        "label",
        "children"
      ],
      "properties": {
        "label": {
          "type": "string",
          "minLength": 1
        },
        "children": {
          "type": "array",
          "items": {
            "$ref": "#/$defs/node"
          }
        }
      }
    },
    "option": {
      "type": "object",
      "required": [
        "value",
        "label"
      ],
      "properties": {
        "value": {
          "type": "string",
          "minLength": 1
        },
        "label": {
          "type": "string",
          "minLength": 1
        }
      }
    },
    "relationSource": {
      "type": "object",
      "required": [
        "kind"
      ],
      "properties": {
        "kind": {
          "enum": [
            "children",
            "filter"
          ]
        },
        "rel": {
          "type": "string"
        },
        "field": {
          "type": "string"
        }
      }
    },
    "relationColumn": {
      "type": "object",
      "required": [
        "key"
      ],
      "properties": {
        "key": {
          "type": "string",
          "minLength": 1
        },
        "editable": {
          "type": "boolean"
        }
      }
    }
  }
}
```

## Affinité entre nœuds d’entrée et types de champs

Chaque nœud d’entrée spécialisé accepte un ensemble de types de champs. Une liaison hors de cet ensemble produit un avertissement : le contrôle s’affiche, mais la valeur peut échouer à la validation lors de l’enregistrement. Le nœud `input` automatique affiche le contrôle préféré pour le type du champ lié.

| Nœud d’entrée | Types de champs acceptés |
| --- | --- |
| `input-color` | `color` |
| `input-date` | `date` |
| `input-dateperiod` | `dateperiod` |
| `input-datetime` | `datetime` |
| `input-file` | `file` |
| `input-list` | `array` |
| `input-longtext` | `longtext` |
| `input-money` | `money` |
| `input-period` | `period` |
| `input-reference` | `reference` |
| `input-secret` | `secret` |
| `input-select` | `enum` |
| `input-text` | `any`, `date`, `duration`, `enum`, `integer`, `phone`, `string`, `url` |
| `input-toggle` | `boolean` |

## Règles que le schéma ne peut pas exprimer

| Règle | Ce que le validateur applique |
| --- | --- |
| Discriminant `type` manquant | Un nœud sans `type` non vide provoque une erreur. Le message liste les clés portées par le nœud. |
| Type de nœud inconnu | Un type hors de la table des nœuds déclenche un avertissement ; le frontend n’affiche rien pour ce nœud. |
| Formes des propriétés obligatoires | `children`, `tabs` et `options` doivent être des tableaux. `source` doit être un objet. Toute autre propriété obligatoire doit être une chaîne non vide. |
| Liaisons d’entrée avec chemin pointé | Un nœud `input` ou `input-*` lié à un chemin pointé provoque une erreur. Encapsulez le champ de premier niveau dans un nœud `object` et liez le nom simple du sous-champ. |
| Cible de liaison inconnue | Un nœud d’entrée lié à un champ qui n’existe pas dans le périmètre actuel provoque une erreur. |
| Liaisons des conteneurs et des champs calculés | Une entrée scalaire ne peut pas être liée à un champ `array`, `object`, `dictionary` ou `data`, ni à un champ sans définition de type. `input-list` est le seul éditeur de tableaux. |
| Liaisons `read_only` | Un nœud d’entrée lié à un champ `read_only` déclenche un avertissement : la valeur ne peut jamais être enregistrée. |
| Types d’éléments de `input-list` | `input-list` émet un avertissement si le type de ses éléments ne correspond à aucune des valeurs : color, phone, string, url. Une cible qui n’est pas un champ `array` déclenche aussi un avertissement. |
| Tokens de fichier dans les URL | Un nœud `link`, `email` ou `image` qui interpole un `$token` correspondant à un champ `file` déclenche un avertissement : affichez les fichiers avec une ligne `field` et les images avec `image-artifact`. |
| Cibles des enveloppes | `object` et `dict` exigent une cible `object` ou `dictionary` ; `array` exige une cible `array`. Une forme différente déclenche un avertissement. Un nœud `if` accepte tout type de champ. |
| Types de source de relation | `source.kind` doit être `children` (avec `rel`) ou `filter` (avec `field`). Toute autre valeur provoque une erreur. |
| Modifiabilité des relations | `editable: true` sur une relation liée par `filter` provoque une erreur : les lignes n’appartiennent pas au parent. |
| Colonnes de relation | Une colonne doit être un objet avec une clé `key` non vide. `editable` sur une clé de colonne pointée déclenche un avertissement : l’option ne permet de modifier que les champs propres au document de la ligne. |
| Options de `input-select` | Un tableau `options` vide déclenche un avertissement. Une entrée d’option qui n’est pas un objet, ou à laquelle il manque une chaîne pour `value` ou `label`, provoque une erreur. |
| Entrées `tabs` | Une entrée `tabs` doit être un objet avec `label` et `children`. |
| Cible d’action | Un nœud `action` qui nomme une action non déclarée par le doctype propriétaire provoque une erreur : l’action ne pourrait jamais aboutir. |
| Types de champ conteneurs | Le validateur traite array, data, dictionary, object comme des types de conteneur pour les vérifications de liaison. |

## Voir aussi

- [Modèles de vue](/fr/build/model/views/document-pages/) — comment écrire l’arbre que ce schéma décrit.
