# QB-2026-11-30-04 — The delete-domain confirmation code disappears while typing

| Field      | Value                                                     |
| ---------- | --------------------------------------------------------- |
| Issue      | `quality-assurance.Issue.06H2Q13P5RG96KGTBG0XS17GQ3`      |
| Title      | delete a published domain                                 |
| Status     | open → **verified** → **fixed** (2026-11-30)             |
| Filed      | 2026-11-30                                                |
| Verified   | 2026-11-30 against `6e3e60e` (branch `0.2.5`)             |
| Area       | frontend — `DeleteDomainDialog`                           |
| Severity   | 🟡 usability (the user must memorize the code)            |
| Reporter   | QA                                                        |

## Problem

To delete a published domain, the user must retype a confirmation code. The
code shows only in the input field, so it disappears as soon as the user starts
to type. The user must remember the code by heart. The user asks for the code
to stay visible while typing.

## Verified behaviour in the code

`frontend/src/lib/components/features/configure/DeleteDomainDialog.svelte`
shows the code in exactly one place: the input **placeholder**
(`placeholder={m.configure_confirm_placeholder({ name: domain.id })}`,
line 77). The English text is "Type {name} to confirm"
(`frontend/messages/en.json:379`).

A placeholder disappears on the first keystroke. The dialog description
(`m.configure_domains_delete_dialog_desc`, lines 64-66) names the domain id only
as `{id}` in a sentence, and the sentence does not put the value in a copyable
block. So once the user types, no visible reference to the code remains. The
report is confirmed.

The code to retype is `domain.id` (a ULID). The submit button stays disabled
until `confirmText === domain.id` (line 87).

## Way to fix

Write the domain name typed by the user, not the draft id generated. So if the user create a new domain called "example" and the domain get an id "_xxxxx", the user should type "example". 
Same for the doctypes deletion.

## Consistency

Check the other typed-confirmation dialogs (for example the app delete flow) for
the same placeholder-only pattern. Apply the same block if they repeat it.
