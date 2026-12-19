# Working in this repository

Rules for people and agents who change `LinumIQ/ha-shared`, the parts that the LinumIQ Home
Assistant products share. `README.md` says what is here and how the product repositories use
it; `ui/README.md` and `brand/README.md` are the specifications of those two folders.

## What a change here does

Nothing here reaches a user directly. A product repository
([ha-linumiq-tunnel](https://github.com/LinumIQ/ha-linumiq-tunnel),
[ha-caddy-mtls](https://github.com/LinumIQ/ha-caddy-mtls)) pins one commit of this
repository (`shared.lock` there) and holds **copies** of the shared files, written by its
`scripts/sync-shared.sh` with the rules of `scripts/sync.sh` here. Its CI calls the reusable
workflows of `.github/workflows/` at the same commit. So:

- a change here is rolled out by moving the pin in each product repository
  (`scripts/sync-shared.sh --update` there), which syncs the copies; then the product's own
  release rules apply (a changed copy of either kind needs a new version of the product,
  which is an app version and a GitHub release with the same number: a product has one
  version number, and `integration-ci.yml` fails when `<app>/config.yaml` and the
  integration's `manifest.json` name different versions);
- develop against a product before pushing here: `HA_SHARED_DIR=<this checkout>
  scripts/sync-shared.sh` in the product uses this working tree as it is, and the product's
  tests then run against the change;
- a copied file must work in **both** products; product-specific values come in as
  parameters (`scripts/sync.sh --app --panel --brand --domain`) or stay in the product.

## Rules

- **No file named `config.yaml`, `config.yml` or `config.json` in anything that is copied**
  (`ui/static/`, `ui/templates/`, `brand/<product>/`, `app/`, `integration/companion/`): the
  Supervisor reads such a file in a product repository as an app. `scripts/sync.sh` refuses
  one, and refuses symbolic links.
- **Panel files** (`ui/`): every URL stays relative (the panels are served under Home
  Assistant's ingress path) and nothing is loaded from another host. Buttons are blue in both
  modes; orange is for highlights, warnings and badges, never a button.
- **`app/integration_api.py`** runs inside both apps: standard library only, no framework
  import. Its tests (`app/tests/`) run here; each app tests its own wiring.
- **`integration/companion/`** runs inside both integrations (Home Assistant Core). It has
  no test suite here: both products' suites test it. Before the products' pin moves, sync
  it into both with `HA_SHARED_DIR` and run their tests (README "Changing a shared file").
  Here CI runs ruff over `integration/` with `integration/ruff.toml`, the products' settings.
- **Brand images** are rendered, never drawn by hand: change `brand/<product>/*.svg` or the
  tools, run `node render.mjs`, look at the result, commit sources and PNGs together
  (`brand/README.md`). The integration images must pass hassfest's brand image rules
  (`render.mjs --check` applies them).
- **`main` is never rewritten** (no force push, no rebase or amend of a pushed commit): the
  products pin commits of it, and their CI fails when the pin is no longer on `main`.
- **Reusable workflows** are called from other repositories: everything they need arrives
  as an input, `permissions: {}` at the top and the minimum per job (the caller must grant at
  least that), every action pinned by commit SHA with the version as a comment, checkout with
  `persist-credentials: false`, inputs reach shell code only through `env:`. A change of an
  input is a change of the contract with both product repositories: keep old inputs working
  or move both callers in the same roll-out.
- Everything is pinned exactly (npm versions without ranges, actions by SHA, font downloads
  by checksum). No secrets, real host names or addresses; examples use `home.example.com`.

## The integrations' common part

`integration/companion/` is copied into each product as
`custom_components/<domain>/companion/`.

| Module | What |
|---|---|
| `product.py` | `Product`, the description of one product (names, repository, the start options the setup asks for, `panel_title`); `HOSTNAME_PATTERN`, `EMAIL_PATTERN`, the setup's checks of a domain and an e-mail address |
| `entry.py` | setting up and unloading the config entry with the product's platforms; first on every setup attempt (also one that ends in a retry, since it needs no Supervisor), it removes the entry's entity-registry entries in the domain `switch` (leftovers of Caddy mTLS Proxy 3.2.0 and LinumIQ Tunnel 3.1.0, which had switches) |
| `flow.py` | the setup: adds the app repository, installs the app (and then switches on its **Show in sidebar**), asks for the product's start options, starts the app; with an app that was installed before, it connects to it and leaves its sidebar entry alone. Its closing text links to the app's web interface and to the app's page (tabs **Configuration** and **Info**) |
| `coordinator.py` | reads the app's state and start settings from the Supervisor (one `addon_info` call) and its status endpoint every 30 seconds |
| `entity.py`, `binary_sensor.py`, `sensor.py`, `payload.py` | the base entity, the entities every product has, reading the status payload |
| `diagnostics.py` | the entry, the app's state and its four start settings (read only), the last status, without the token |
| `supervisor.py` | every Supervisor call; `supervisor_message`, `options_message`; `APP_SETTINGS`, the four start settings of the app's page as the Supervisor reports them |
| `const.py` | the shared constants (the status endpoint, the poll interval, the start limit) |

Where a product plugs in:

- **`Product`** in its `const.py`. `panel_title` is required: the title of the app's sidebar
  entry, equal to `panel_title` of the app's `config.yaml` (the setup's texts name it; the
  products' `tests/test_translations.py` compares the two).
- **Platforms**: `PLATFORMS` in its `__init__.py` names `binary_sensor` and `sensor`; each
  platform file passes the product's entity descriptions to the shared `async_add_*`.
- **Texts** in the product's `translations/en.json`: the lists of `flow.py`
  (`ABORT_REASONS`, `PROGRESS_STEPS`, `FORM_STEPS`, `ENTRY_TEXTS` for `config.create_entry`,
  and the placeholders the texts may use) name the keys a product must have; its tests
  compare them with the file.

What the common part holds to, and why:

- **The integration does not repeat the app's page.** The app's settings, host ports and
  start settings (**Start on boot**, **Watchdog**, **Auto update**, **Show in sidebar**) are
  the Supervisor's, and Home Assistant shows them on the app's own page (**Settings > Apps**,
  tabs **Info** and **Configuration**) for every app, installed with the integration or
  without. A second set of controls on the integration's pages would show the same values in
  two places and would have to follow every change of that page. The integration links
  there instead: its setup's closing text names the page and links to both tabs
  (`/config/app/<slug>/info`, `/config/app/<slug>/config`), and **Visit** on the device opens
  the app's web interface. It reads the start settings only for its diagnostics. Besides the
  start options its setup asks for, the one setting it changes is **Show in sidebar**, once,
  on the path that installs the app (below).
- **No option value in a message or a log line.** The Supervisor answers refused options
  with a message that ends in `. Got {...}`, the submitted set with its passwords; a start
  answers stored options it refuses the same way. `supervisor_message`, which every
  Supervisor message passes, cuts it before the values; every message from validating or
  saving options also goes through `options_message`, which removes the values of password
  options, before it reaches a dialog, an error or a log line. An error that passes on the
  message of a start or an options call is raised `from None`, so that no traceback prints
  the Supervisor's own error. The paths where this applies are the setup's: its options step
  (validating and saving the start options), its start of the app, and the call that
  switches on **Show in sidebar** after an installation. The app's options are never kept in
  the coordinator's data or in diagnostics.
- **The setup changes the sidebar only for an app it installs itself.** An app that was
  installed before keeps the user's choice.
- **Both Home Assistant lines.** Every call and model field used must exist in the oldest
  supported release (`tests/requirements-min.txt` of the products) and the current one; both
  products' suites run on both.

## Checks

What `ci.yml` runs, and how to run it here:

```sh
python3 -m unittest discover -s app/tests -v              # app/integration_api.py
ruff check --config integration/ruff.toml integration      # the ruff of scripts/requirements-ruff.txt
ruff format --check --config integration/ruff.toml integration
bash scripts/tests/test-sync.sh                            # sync.sh against fixtures
bash scripts/tests/test-publish-decision.sh                # app-publish.yml's decision and main-now steps
bash scripts/tests/test-integration-version.sh             # integration-ci.yml's version check (needs mikefarah/yq v4)
bash scripts/tests/test-workflow-refs.sh                   # check-workflow-refs.sh (needs mikefarah/yq v4)
bash scripts/tests/test-sync-shared.sh ../ha-linumiq-tunnel/scripts/sync-shared.sh \
    ../ha-caddy-mtls/scripts/sync-shared.sh                # the products' wrapper (their CI runs it)
(cd brand && npm ci --ignore-scripts && node render.mjs --check && node render.mjs --census)
yamllint --strict .
shellcheck -e SC1008,SC1083,SC1091,SC2016 -s bash scripts/*.sh scripts/tests/*.sh
actionlint                                                 # every workflow
```

Local only (they need downloads or the product checkouts next to this one):
`node brand/logo.mjs --check --font <Roboto-Bold.ttf>` (the logo texts against the products'
app names), `python3 ui/preview/render-previews.py` (panel previews from both products;
`--repos <dir>` if the checkouts are elsewhere), `node ui/tools/make-logo.mjs --check`.
