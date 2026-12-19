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
