---
title: CLI des apps Facet
description: Commandes et options de l’outil développeur @facetapp/cli.
audience: [developer]
type: reference
features: [APP-09]
verified_at: 6da9242
---

> Généré depuis `packages/cli` par `make gen-docs-npm-cli`. Ne modifiez pas ce fichier à la main.

Vous déployez le build d’une app ou exécutez une instance de dev locale, et vous avez besoin des commandes et options exactes. Le tableau et les blocs d’aide capturés ci-dessous listent tout ce que fait `@facetapp/cli`. Le guide [Premiers pas avec le CLI dev](/fr/build/apps/quickstart/) vous accompagne lors du premier déploiement ; cette page est la référence exhaustive des commandes.

Le paquet npm `@facetapp/cli` déploie un dossier de build statique comme nouvelle révision d’une app Facet. Il met aussi en place une instance de dev locale en conteneurs, liste et active les révisions, et gère la connexion à une instance Facet. Aucune installation n’est nécessaire : lancez les commandes via `pnpx @facetapp/cli`. Le paquet demande Node 20 ou plus récent. Les commandes lisent `facet.config.json` dans le répertoire courant ; `init` l’écrit.

## Commandes

| Commande | Options | Objectif |
| --- | --- | --- |
| `init` | `--yes`, `--app <slug>`, `--build <dir>`, `--server <url>` | Écrire un fichier `facet.config.json` pour ce projet. |
| `dev:install` | `--dir <path>`, `--hostname <name>`, `--port <n>`, `--watch <dir>`, `--no-watch`, `--no-start`, `--no-key`, `--force`, `--reset`, `--yes` | Créer ou réparer une instance de dev locale (opération idempotente). |
| `dev:key` | `--dir <path>`, `--force`, `--role <name>` | Générer la clé API de dev pour une stack locale via le backend (sans navigateur). |
| `dev:status` | `--dir <path>` | Indiquer si la stack de dev locale est présente et opérationnelle. |
| `dev:stop` | `--dir <path>`, `--remove` | Arrêter la stack de dev locale. Les données sont conservées. |
| `connect` | `--target <name>`, `--url <url>`, `--json`, `--device`, `--no-wait`, `--resume`, `--timeout <seconds>` | Se connecter à une instance Facet et montrer comment stocker une clé API de projet. |
| `apikey` | `--target <name>`, `--set <key>` | Afficher la clé API stockée pour ce projet (pour `Authorization: Bearer`). |
| `host` | `--target <name>` | Afficher l’URL de l’instance pour ce projet (pour construire les URL de requêtes). |
| `login` | `--target <name>`, `--device`, `--no-wait`, `--resume`, `--timeout <seconds>` | Se connecter à une instance Facet et stocker la session. |
| `logout` | `--target <name>` | Supprimer la session stockée pour une instance Facet. |
| `whoami` | `--target <name>` | Afficher le compte, le rôle, l’instance et la révision active enregistrés. |
| `discover` | `--target <name>`, `--app <slug>`, `--role <id>`, `--out <file>` | Récupérer le payload de découverte de l’app : permissions, grants, schémas de doctypes. |
| `deploy` | `--target <name>`, `--note <text>`, `--no-activate` | Téléverser le dossier de build comme nouveau déploiement de l’app. |
| `releases` | `--target <name>` | Lister les déploiements de l’app, du plus récent au plus ancien. |
| `rollback <revision>` | `--target <name>` | Faire d’une révision plus ancienne le déploiement actif. |
| `help [command]` | — | Afficher l’aide d’une commande. |

## Sortie de l’aide

Les blocs ci-dessous reproduisent sans modification les sorties d’aide en anglais du paquet.

### `facet-cli`
```text
Usage: facet-cli [options] [command]

Command-line interface for Facet.

Options:
  -V, --version                  output the version number
  -h, --help                     display help for command

Commands:
  init [options]                 Write a facet.config.json file for this
                                 project.
  dev:install [options]          Create or repair a local dev instance
                                 (idempotent).
  dev:key [options]              Mint the dev API key for a local stack through
                                 the backend (no browser).
  dev:status [options]           Show whether the local dev stack is present and
                                 healthy.
  dev:stop [options]             Stop the local dev stack. Data is kept.
  connect [options]              Sign in to a Facet instance and show how to
                                 store a project API key.
  apikey [options]               Print the stored API key for this project (for
                                 Authorization: Bearer).
  host [options]                 Print the instance URL for this project (for
                                 building request URLs).
  login [options]                Sign in to a Facet instance and store the
                                 session.
  logout [options]               Remove the stored session for a Facet instance.
  whoami [options]               Show the stored account, role, instance, and
                                 active revision.
  discover [options]             Fetch the app discovery payload: permissions,
                                 grants, doctype schemas.
  deploy [options]               Upload the build folder as a new deployment of
                                 the app.
  releases [options]             List the deployments of the app, newest first.
  rollback [options] <revision>  Set an older revision as the active deployment.
  help [command]                 display help for command
```

### `facet-cli init`
```text
Usage: facet-cli init [options]

Write a facet.config.json file for this project.

Options:
  --yes           Create the app without asking for confirmation.
  --app <slug>    App slug to write to the config.
  --build <dir>   Build folder to upload (default: dist).
  --server <url>  Facet instance URL to add as the default target.
  -h, --help      display help for command
```

### `facet-cli dev:install`
```text
Usage: facet-cli dev:install [options]

Create or repair a local dev instance (idempotent).

Options:
  --dir <path>       Folder to hold the stack (default: current directory).
  --hostname <name>  Public hostname (default: facet.localhost).
  --port <n>         HTTPS port (default: 3443).
  --watch <dir>      Folder for your own doctypes (default: domains).
  --no-watch         Do not watch a folder for doctypes.
  --no-start         Write the stack files but do not start it.
  --no-key           Do not fetch an API key after the stack starts.
  --force            Recreate containers and pull images. Data and secrets are
                     kept.
  --reset            Delete the database and all volumes, then rebuild. Keeps
                     the doctype folder.
  --yes              Non-interactive: take every default.
  -h, --help         display help for command
```

### `facet-cli dev:key`
```text
Usage: facet-cli dev:key [options]

Mint the dev API key for a local stack through the backend (no browser).

Options:
  --dir <path>   Folder holding the stack (default: current directory).
  --force        Mint a new key even when the stored one still works.
  --role <name>  Role to pin the key to (id or name; the dev admin must hold
                 it).
  -h, --help     display help for command
```

### `facet-cli dev:status`
```text
Usage: facet-cli dev:status [options]

Show whether the local dev stack is present and healthy.

Options:
  --dir <path>  Folder holding the stack (default: current directory).
  -h, --help    display help for command
```

### `facet-cli dev:stop`
```text
Usage: facet-cli dev:stop [options]

Stop the local dev stack. Data is kept.

Options:
  --dir <path>  Folder holding the stack (default: current directory).
  --remove      Remove the containers too, keeping every volume.
  -h, --help    display help for command
```

### `facet-cli connect`
```text
Usage: facet-cli connect [options]

Sign in to a Facet instance and show how to store a project API key.

Options:
  --target <name>      Named target from facet.config.json to connect to.
  --url <url>          Instance URL when this folder has no facet.config.json.
  --json               Print one JSON result object instead of text lines.
  --device             Sign in with the device code flow (for agents and remote
                       hosts).
  --no-wait            Print the sign-in URL and exit; finish with --resume.
  --resume             Finish a device sign-in started with --no-wait.
  --timeout <seconds>  How long --resume waits for approval (default: time
                       left).
  -h, --help           display help for command
```

### `facet-cli apikey`
```text
Usage: facet-cli apikey [options]

Print the stored API key for this project (for Authorization: Bearer).

Options:
  --target <name>  Named target from facet.config.json to read the key for.
  --set <key>      Store a key made in the web UI. Pass - to read the key from
                   stdin.
  -h, --help       display help for command
```

### `facet-cli host`
```text
Usage: facet-cli host [options]

Print the instance URL for this project (for building request URLs).

Options:
  --target <name>  Named target from facet.config.json to read the URL for.
  -h, --help       display help for command
```

### `facet-cli login`
```text
Usage: facet-cli login [options]

Sign in to a Facet instance and store the session.

Options:
  --target <name>      Named target from facet.config.json to sign in to.
  --device             Sign in with the device code flow (for agents and remote
                       hosts).
  --no-wait            Print the sign-in URL and exit; finish with --resume.
  --resume             Finish a device sign-in started with --no-wait.
  --timeout <seconds>  How long --resume waits for approval (default: time
                       left).
  -h, --help           display help for command
```

### `facet-cli logout`
```text
Usage: facet-cli logout [options]

Remove the stored session for a Facet instance.

Options:
  --target <name>  Named target from facet.config.json to sign out of.
  -h, --help       display help for command
```

### `facet-cli whoami`
```text
Usage: facet-cli whoami [options]

Show the stored account, role, instance, and active revision.

Options:
  --target <name>  Named target from facet.config.json to ask.
  -h, --help       display help for command
```

### `facet-cli discover`
```text
Usage: facet-cli discover [options]

Fetch the app discovery payload: permissions, grants, doctype schemas.

Options:
  --target <name>  Named target from facet.config.json to ask.
  --app <slug>     App slug to ask for (default: "app" from facet.config.json).
  --role <id>      Role to build the answer for (default: your active role).
  --out <file>     Write the payload to a file; later runs revalidate it with
                   the stored ETag.
  -h, --help       display help for command
```

### `facet-cli deploy`
```text
Usage: facet-cli deploy [options]

Upload the build folder as a new deployment of the app.

Options:
  --target <name>  Named target from facet.config.json to deploy to.
  --note <text>    Short note to attach to the new deployment.
  --no-activate    Keep the new deployment inactive after the upload.
  -h, --help       display help for command
```

### `facet-cli releases`
```text
Usage: facet-cli releases [options]

List the deployments of the app, newest first.

Options:
  --target <name>  Named target from facet.config.json to ask.
  -h, --help       display help for command
```

### `facet-cli rollback`
```text
Usage: facet-cli rollback [options] <revision>

Set an older revision as the active deployment.

Options:
  --target <name>  Named target from facet.config.json to ask.
  -h, --help       display help for command
```

## Voir aussi

- [Premiers pas avec le CLI dev](/fr/build/apps/quickstart/) — premier déploiement sans installation.
- [Héberger et déployer des apps](/fr/build/apps/host/deploy/) — ce qu’est un déploiement et comment fonctionne l’activation.
