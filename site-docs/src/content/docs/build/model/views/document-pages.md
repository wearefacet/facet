---
type: how-to
title: Design document pages
description: Lay out the document page, the form, and the peek panel with view templates.
audience: [author]
features: [DOM-22, FE-04]
sidebar:
  order: 1
verified_at: f1881aa
---

Your users open one document a hundred times a day, and the default layout
shows every field in one long column. A view template is a small layout tree
stored on the doctype. Facet renders it on the show page, the form, and the
peek panel, so a warehouse team sees a status chip and grouped sections
instead of a field list. No code is needed — the template is a JSON tree you
edit in the Builder or in a YAML file.

## When to use this

- The default field list hides the structure of your documents.
- You want a header with a status chip, grouped sections, or a table of
  child rows.
- The form should place fields side by side instead of one long column.

## Before you start

- **Update rights** on the doctype definition.
- **The fields.** Know the field names and types you want to show.
- **The Views tab.** Open the doctype in **Configure** (or the draft in the
  **Builder**), then the **Views** tab. It lists the five kinds with a
  preview, and an **Edit** mode with a JSON editor.

## The five kinds

Each template has a kind. One template per kind:

| Kind | Surface |
| --- | --- |
| `view` | The document show page. |
| `form` | The new and edit forms. |
| `quickView` | The peek panel beside a list. |
| `card` | The card on a kanban board. |
| `inline` | A row inside an editable relation table. |

A new doctype starts with no templates, and the fallback depends on the kind.
The show page tries `view`, then `quickView`, before it displays the stored
fields. Without `form`, the form shows one control per editable field.
Without `quickView`, the peek drawer displays the stored fields. An inline
relation row tries `inline`, then `quickView`, before it displays a capsule.
Without `card`, a kanban card shows only its identity. Missing kinds produce
info notices in the check report, not errors.

## Build the layout from nodes

A template is a tree of nodes. Each node has a `type` and a few properties.
The nodes you use most:

| Node | Purpose |
| --- | --- |
| `section` | A labelled group of rows. |
| `header` | The page header: status chip, chips, subtitle, logo. |
| `field` | One labelled value row. Write the value as `$field_name`. |
| `markdown` | A long text field, rendered as markdown. |
| `grid`, `row`, `col` | Layout containers. A `grid` takes fractions like `3 1`. |
| `tabs` | Tabbed areas; each `tab` holds children. |
| `sidebar` | The right rail of a show page; add `record-meta` inside for provenance. |
| `relation` | A table of child or linked documents, with `columns`. |
| `input` | A form control; it picks the control from the declared field type. |
| `action` | A button that runs one named doctype action on the current document. |

More node types exist for conditions (`if`), nested data (`object`, `array`,
`dict`), links (`link`, `email`), pictures (`image-artifact`), and forced
controls (`input-text`, `input-money`). The full node grammar with every
required property lives in the [DVT template
schema](/reference/dvt-schema/).

### The action node

An `action` node turns a declared doctype action into a button on the show
page or peek panel. It carries the `action` key (the named action), a
`label`, and two optional keys: `variant` (`primary`, `secondary`, or
`danger`) and `confirm` (copy shown before the call runs). A form template
ignores the node — a form is a save surface, not an action surface.

```json
{ "type": "action", "action": "archive", "label": "Archive item",
  "variant": "danger", "confirm": "Archive this item?" }
```

Facet shows the button only when the active role holds the action grant and
the document's state passes the action's `states` gate — otherwise the node
hides. When the action declares required arguments, a dialog asks for them
before the call. After the action completes, the page refreshes so the new
state shows. The backend re-checks the grant on every call, so a stale
permission ends as an error banner, never a silent no-op.

Declare the action on the doctype first. The write validator treats an action
node whose key the doctype does not declare as an error and refuses the
template write. The `/check` report shows the same finding as a warning. See
[Named actions](/build/model/behaviour/named-actions/) for the declaration.

## Save and check

Save the template. The write validator refuses each error-severity finding.
The `/check` report downgrades every DocumentView template finding to a
warning; it never blocks a write.

- an `input` bound to an unknown field, to a dotted path, or to a container
  or computed field is an error — the template write is refused,
- an `input` bound to a `read_only` field is a warning — the template write
  is allowed, but the form cannot save that value,
- an unknown node type or a duplicate relation column is an error — the
  template write is refused,
- an empty options list is a warning — the template write is allowed, and the
  node renders without choices.

Each issue names its place in the tree, for example
`template.children.2.field`. Open the Views tab, walk to that node, and fix
the binding. Run **Check** to see the full report — see [Check before you
publish](/build/model/in-app/check-before-publish/).

## Example

The Brightwater `equipment.Item` doctype carries a `form` template. Its
complete `template` value:

```json
{
  "type": "col",
  "children": [
    { "type": "section", "label": "Item", "children": [
      { "type": "row", "layout": "2fr 1fr", "children": [
        { "type": "input", "field": "name" },
        { "type": "input", "field": "category" }
      ]}
    ]},
    { "type": "section", "label": "Stock", "children": [
      { "type": "row", "layout": "repeat(3, minmax(140px, 1fr))", "children": [
        { "type": "input", "field": "status" },
        { "type": "input", "field": "serial_number" },
        { "type": "input", "field": "purchase_price" }
      ]}
    ]},
    { "type": "section", "label": "Notes", "children": [
      { "type": "input", "field": "notes" }
    ]}
  ]
}
```

The new-item form renders three labelled groups. `name` and its category sit
side by side, the three stock fields share one row, and notes take the full
width. Each `input` picks its control from the declared field type: a
reference picker for `category`, a status select for `status`, a money field
for `purchase_price`.

The same doctype carries a `card` template for the kanban board:

```json
{
  "type": "col",
  "children": [
    { "type": "field", "label": "Status", "value": "$status" },
    { "type": "field", "label": "Serial number", "value": "$serial_number" }
  ]
}
```

Every card on the maintenance board's sibling item lists shows the status
and the serial. Reference values never show as raw ids: a `$field` that
points at another document renders the referenced document's label.

In files, the two templates live at
`views/equipment.Item/document_views/form.yml` and `.../card.yml` inside the
domain folder — see [The domain file layout](/build/model/in-files/domain-files/).

## Troubleshooting

**A field row shows nothing.**

The `$field_name` in the template does not match a stored field. Check the
spelling against the doctype definition.

**A form control is missing for a field.**

The field is read-only, or its type has no control in that node. Use the
plain `input` node, which picks the control from the declared type.

**The check lists template issues with paths like `template.children.2`.**

Each issue names its place in the tree. Open the Views tab, walk to that
node, and fix the binding or the property.

## Related

- [DVT template schema](/reference/dvt-schema/) — every node type and required property.
- [Named actions](/build/model/behaviour/named-actions/) — the actions a button runs.
- [Lists, boards and calendars](/build/model/views/lists-boards-calendars/) — configure the list pages beside the document pages.
- [How old documents follow a new schema](/build/deeper/documents-and-projections/) — what a document page renders from.
