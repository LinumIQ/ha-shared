#!/usr/bin/env bash
# ==============================================================================
# Self-test of a product repository's scripts/sync-shared.sh (the wrapper that
# pins LinumIQ/ha-shared and runs its scripts/sync.sh), against fixtures in a
# temporary directory: a miniature ha-shared git repository (with this
# checkout's scripts/sync.sh; main, an older commit of main and a fork's
# commit), a miniature product around a copy of the wrapper, git redirected
# from github.com to the fixture and a fake curl for codeload.github.com.
# Needs bash, git, gzip, tar; no network. Exit 0 = every case passed.
#
#   bash scripts/tests/test-sync-shared.sh <product>/scripts/sync-shared.sh...
#
# app-ci.yml runs it in each product repository with ha-shared at the pin.
# ==============================================================================
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYNC_SRC="${HERE}/../sync.sh"
(( $# > 0 )) || { printf 'usage: %s <product>/scripts/sync-shared.sh...\n' "${0##*/}" >&2; exit 2; }
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

PASSED=0 FAILED=0 PREFIX=""
pass() { PASSED=$((PASSED + 1)); printf 'ok      %s%s\n' "${PREFIX}" "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAILED  %s%s\n' "${PREFIX}" "$1"; }
OUT=""
# expect <description> <wanted exit code> <wrapper arguments...>: runs the
# wrapper with the fixtures' environment (plus EXTRA_ENV), output in OUT.
EXTRA_ENV=()
expect() {
    local what="$1" want="$2" got=0
    shift 2
    OUT="$(env "${ENV[@]}" "${EXTRA_ENV[@]}" bash "${P}/scripts/sync-shared.sh" "$@" 2>&1)" || got=$?
    if [[ "${got}" == "${want}" ]]; then pass "${what}"; else fail "${what} (exit ${got}, wanted ${want}): ${OUT}"; fi
}
contains() { if grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: no '$2' in: ${OUT}"; fi; }
lacks() { if ! grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: '$2' in: ${OUT}"; fi; }
line_is() {
    local got
    got="$(sed -n "$3p" "$2")"
    if [[ "${got}" == "$4" ]]; then pass "$1"; else fail "$1: line $3 of ${2##*/} is '${got}', wanted '$4'"; fi
}
lock_is() {
    local got
    got="$(grep -v '^#' "${P}/shared.lock")"
    if [[ "${got}" == "$2" ]]; then pass "$1"; else fail "$1: shared.lock holds ${got}, wanted $2"; fi
}

# git without the developer's configuration; github.com/LinumIQ/ha-shared is
# the fixture, and no other remote is reachable.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ALLOW_PROTOCOL=file
G=(git -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false)

# --- the fake curl (codeload.github.com/LinumIQ/ha-shared/tar.gz/<commit>) -------------
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
out="" url=""
while (($#)); do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --proto | --retry) shift 2 ;;
        -fsSL | --tlsv1.2) shift ;;
        -*) echo "fake curl: unexpected option $1" >&2; exit 98 ;;
        *) url="$1"; shift ;;
    esac
done
[[ "${url}" == https://codeload.github.com/LinumIQ/ha-shared/tar.gz/* ]] || { echo "fake curl: ${url}" >&2; exit 7; }
sha="${url##*/}"
# FAKE_ARCHIVE: serve another commit, or "tree" (an archive without a commit id).
what="${FAKE_ARCHIVE:-${sha}}"
[[ "${what}" != tree ]] || what="${sha}^{tree}"
git -C "${FIXTURE}" cat-file -e "${what}" 2>/dev/null || { echo "curl: (22) 404" >&2; exit 22; }
git -C "${FIXTURE}" archive --format=tar --prefix="ha-shared-${sha}/" "${what}" | gzip -n >"${out}"
FAKE
chmod +x "${WORK}/bin/curl"

run_wrapper_tests() {
    local wrapper="$1" app panel brand domain n
    app="$(sed -n 's/^APP="\(.*\)"$/\1/p' "${wrapper}")"
    panel="$(sed -n 's/^PANEL="\(.*\)"$/\1/p' "${wrapper}")"
    brand="$(sed -n 's/^BRAND="\(.*\)"$/\1/p' "${wrapper}")"
    domain="$(sed -n 's/^DOMAIN="\(.*\)"$/\1/p' "${wrapper}")"
    PREFIX="[${app}] "
    rm -rf "${WORK}/ha-shared" "${WORK}/product" "${WORK}/fork-tree"

    # --- the ha-shared fixture: main = C1 - C2, a fork's commit F on top of C2 ----
    S="${WORK}/ha-shared"
    mkdir -p "${S}/scripts" "${S}/ui/static" "${S}/ui/templates" "${S}/brand/${brand}/app" \
        "${S}/brand/${brand}/integration" "${S}/app" "${S}/integration/companion"
    cp "${SYNC_SRC}" "${S}/scripts/sync.sh"
    printf ':root { --v: 1; }\n' >"${S}/ui/static/linumiq.css"
    printf '<!doctype html>\n' >"${S}/ui/templates/_layout.html"
    printf '<svg/>\n' >"${S}/brand/${brand}/icon.svg"
    for n in app/icon app/logo integration/icon integration/logo; do printf '%s' "${n}" >"${S}/brand/${brand}/${n}.png"; done
    printf 'PREFIX = "/integration/"\n' >"${S}/app/integration_api.py"
    printf 'VALUE = 1\n' >"${S}/integration/companion/__init__.py"
    "${G[@]}" -C "${S}" init -q -b main
    "${G[@]}" -C "${S}" config uploadpack.allowFilter true
    "${G[@]}" -C "${S}" add -A
    "${G[@]}" -C "${S}" commit -q -m one
    C1="$(git -C "${S}" rev-parse HEAD)"
    printf ':root { --v: 2; }\n' >"${S}/ui/static/linumiq.css"
    "${G[@]}" -C "${S}" commit -q -am two
    C2="$(git -C "${S}" rev-parse HEAD)"
    "${G[@]}" -C "${S}" checkout -q -b fork
    printf ':root { --v: 666; }\n' >"${S}/ui/static/linumiq.css"
    "${G[@]}" -C "${S}" commit -q -am fork
    F="$(git -C "${S}" rev-parse HEAD)"
    "${G[@]}" -C "${S}" checkout -q main
    "${G[@]}" -C "${S}" branch -q -D fork
    ZERO=0000000000000000000000000000000000000000

    # --- the product fixture ----------------------------------------------------------
    P="${WORK}/product"
    mkdir -p "${P}/scripts" "${P}/${app}/rootfs/usr/lib/${panel}" "${P}/custom_components/${domain}" \
        "${P}/.github/workflows"
    cp "${wrapper}" "${P}/scripts/sync-shared.sh"
    printf '# Pinned commit\n%s\n' "${ZERO}" >"${P}/shared.lock"
    CI="${P}/.github/workflows/ci.yml" PUB="${P}/.github/workflows/publish.yml"
    cat >"${CI}" <<EOF
---
# LinumIQ/ha-shared/.github/workflows/app-ci.yml@main in a comment line is not read
jobs:
  app:
    uses: LinumIQ/ha-shared/.github/workflows/app-ci.yml@${ZERO} # shared.lock
  local:
    uses: ./.github/workflows/local.yml
EOF
    cat >"${PUB}" <<EOF
---
jobs:
  publish:
    uses: "LinumIQ/ha-shared/.github/workflows/app-publish.yml@${ZERO}"
EOF
    chmod 640 "${PUB}"
    ENV=("PATH=${WORK}/bin:${PATH}" "FIXTURE=${S}" GIT_CONFIG_COUNT=1
        "GIT_CONFIG_KEY_0=url.file://${S}.insteadOf" "GIT_CONFIG_VALUE_0=https://github.com/LinumIQ/ha-shared")
    EXTRA_ENV=()
    local css="${P}/${app}/rootfs/usr/lib/${panel}/static/shared/linumiq.css"

    # --- the placeholder pin -------------------------------------------------------------
    expect "--check with the placeholder pin is exit 2" 2 --check
    contains "it says the repository is not pinned yet" "is not pinned yet"
    expect "a sync with the placeholder pin is exit 2" 2
    EXTRA_ENV=("HA_SHARED_DIR=${S}")
    expect "HA_SHARED_DIR: a sync works with the placeholder pin" 0
    contains "the note says the comparison is with the local checkout" "comparing with the local checkout HA_SHARED_DIR=${S}"
    contains "the note says the pin's checks are not made" "whether the pin is on LinumIQ/ha-shared's main is not checked"
    expect "HA_SHARED_DIR: --check passes" 0 --check
    contains "--check prints the note too" "comparing with the local checkout"
    EXTRA_ENV=()

    # --- --update -------------------------------------------------------------------------
    expect "--update pins the newest commit of main" 0 --update
    contains "it says so" "Pinned LinumIQ/ha-shared at ${C2}"
    lock_is "shared.lock holds main's commit" "${C2}"
    line_is "the uses: line is moved" "${CI}" 5 "    uses: LinumIQ/ha-shared/.github/workflows/app-ci.yml@${C2} # shared.lock"
    line_is "the quoted uses: line is moved" "${PUB}" 4 "    uses: \"LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}\""
    line_is "the comment line is left alone" "${CI}" 2 \
        "# LinumIQ/ha-shared/.github/workflows/app-ci.yml@main in a comment line is not read"
    line_is "the local workflow is left alone" "${CI}" 7 "    uses: ./.github/workflows/local.yml"
    if [[ "$(find "${PUB}" -perm 640)" == "${PUB}" ]]; then pass "the workflow file keeps its mode"; else fail "the workflow file keeps its mode"; fi
    if grep -qF -- '--v: 2;' "${css}"; then pass "the copies are main's"; else fail "the copies are main's"; fi
    expect "--check passes" 0 --check
    contains "--check says so" "Shared copies are in sync (8 paths)."
    lacks "no note without HA_SHARED_DIR" "Note:"
    expect "a sync passes" 0

    printf '/* edited */\n' >>"${css}"
    expect "--check fails on an edited copy" 1 --check
    contains "it names the copy" "stale: ${app}/rootfs/usr/lib/${panel}/static/shared/linumiq.css"
    expect "a sync restores it" 0

    # --- every reference to another repository's workflow is the pin ----------------------
    cp "${CI}" "${WORK}/ci.yml"
    bad_ref() {
        local what="$1" ref="$2"
        cp "${WORK}/ci.yml" "${CI}"
        printf '  extra:\n    uses: %s\n' "${ref}" >>"${CI}"
        expect "${what}: --check fails" 1 --check
        ref="${ref//\"/}"
        contains "${what}: the line is named" ".github/workflows/ci.yml:9: ${ref//\'/}"
    }
    bad_ref "t1 a branch" "LinumIQ/ha-shared/.github/workflows/app-publish.yml@main"
    bad_ref "t2 the owner in another letter case" "linumiq/ha-shared/.github/workflows/app-publish.yml@${C2}"
    bad_ref "another commit of main" "LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C1}"
    bad_ref "t3 another owner" "someone/ha-shared/.github/workflows/app-publish.yml@${C2}"
    bad_ref "t4 quoted, another commit" "\"LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C1}\""
    bad_ref "single-quoted, a short commit" "'LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2:0:7}'"
    bad_ref "no ref" "LinumIQ/ha-shared/.github/workflows/app-publish.yml"
    bad_ref "the folder in another letter case" "LinumIQ/ha-shared/.GitHub/Workflows/app-publish.yml@${C2}"
    bad_ref "another repository's workflow" "actions/reusable/.github/workflows/build.yml@${C2}"
    cp "${WORK}/ci.yml" "${CI}"
    printf '  extra:\n    uses: ./.github/workflows/other.yml\n' >>"${CI}"
    expect "a workflow of this repository is allowed" 0 --check

    # what text cannot judge: YAML could read another reference out of it
    unreadable() {
        local what="$1" lines="$2" reason="$3" at="$4"
        cp "${WORK}/ci.yml" "${CI}"
        printf '%s\n' "${lines}" >>"${CI}"
        expect "${what}: --check refuses it" 1 --check
        contains "${what}: the line is named" "cannot be checked as text: .github/workflows/ci.yml:${at}: (${reason})"
    }
    unreadable "t8 an escaped dot" '  extra:
    uses: "someone/ha-shared/\x2egithub/workflows/app-publish.yml@main"' "an escape" 9
    unreadable "t9 an escaped line break" '  extra:
    uses: "someone/ha-shared/.git\
      hub/workflows/app-publish.yml@main"' "an escape" 9
    unreadable "a folded block scalar, even of the pin" "  extra:
    uses: >-
      LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}" "a block scalar" 9
    unreadable "a literal block scalar" "  extra:
    uses: |
      LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}" "a block scalar" 9
    unreadable "an alias" '  anchor:
    runs-on: ubuntu-latest
    env:
      R: &ref "someone/ha-shared/\x2egithub/workflows/app-publish.yml@main"
    steps:
      - run: true
  extra:
    uses: *ref' "an alias" 15
    unreadable "an anchor with the value on the next line" '  extra:
    uses: &ref
      "someone/ha-shared/\x2egithub/workflows/app-publish.yml@main"' "the value is not on this line" 9
    unreadable "the value on the next line" '  extra:
    uses:
      "someone/ha-shared/\x2egithub/workflows/app-publish.yml@main"' "the value is not on this line" 9
    unreadable "a tag" "  extra:
    uses: !!str LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}" "a tag" 9
    unreadable "an escaped key" '  extra:
    "us\x65s": someone/ha-shared/.github/workflows/app-publish.yml@main' "an escaped key" 9
    unreadable "a flow mapping with an escape" '  extra: {uses: "someone/ha-shared/\x2egithub/workflows/a.yml@main"}' \
        "an escape" 8
    cp "${WORK}/ci.yml" "${CI}"
    printf '  shell:\n    runs-on: ubuntu-latest\n    steps:\n      - run: |\n          echo a \\\n            b\n' >>"${CI}"
    expect "a backslash in a run: block is no reference" 0 --check

    cp "${WORK}/ci.yml" "${CI}"
    {
        printf '  a:\n    uses: LinumIQ/ha-shared/.github/workflows/app-publish.yml@main\n'
        printf '  b:\n    uses: linumiq/HA-SHARED/.github/workflows/app-publish.yml@%s\n' "${C1}"
        printf "  c:\n    uses: 'LinumIQ/ha-shared/.GitHub/workflows/app-publish.yml@%s' # keep\n" "${C1}"
    } >>"${CI}"
    expect "--update moves every reference to LinumIQ/ha-shared" 0 --update "${C2}"
    line_is "a branch is moved" "${CI}" 9 "    uses: LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}"
    line_is "another letter case is moved" "${CI}" 11 "    uses: LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}"
    line_is "a quoted reference keeps its quotes and comment" "${CI}" 13 \
        "    uses: 'LinumIQ/ha-shared/.github/workflows/app-publish.yml@${C2}' # keep"
    expect "--check passes after it" 0 --check
    printf '  d:\n    uses: someone/ha-shared/.github/workflows/app-publish.yml@%s\n' "${C1}" >>"${CI}"
    expect "--update leaves another owner's reference and fails" 1 --update "${C2}"
    contains "it names the line" ".github/workflows/ci.yml:15: someone/ha-shared/.github/workflows/app-publish.yml@${C1}"
    line_is "the line is unchanged" "${CI}" 15 "    uses: someone/ha-shared/.github/workflows/app-publish.yml@${C1}"
    cp "${WORK}/ci.yml" "${CI}"

    # --- the pin is on ha-shared's main, the archive is the pin ----------------------------
    expect "--update to an older commit of main works" 0 --update "${C1}"
    lock_is "shared.lock holds it" "${C1}"
    if grep -qF -- '--v: 1;' "${css}"; then pass "the copies are the older commit's"; else fail "the copies are the older commit's"; fi
    expect "--check passes at the older commit" 0 --check

    expect "--update to a fork's commit is refused" 2 --update "${F}"
    contains "it says why" "refused: ${F} is not on LinumIQ/ha-shared's main"
    lock_is "shared.lock is unchanged" "${C1}"
    if grep -qF -- '--v: 1;' "${css}"; then pass "the copies are unchanged"; else fail "the copies are unchanged"; fi
    expect "--update to an unknown commit is refused" 2 --update "$(printf '%040d' 1)"
    expect "--update to a short commit id is refused" 2 --update "${C1:0:12}"
    contains "it says why" "not a full commit id"

    # a pull request that pins a fork's commit, copies and references included
    mkdir -p "${WORK}/fork-tree"
    git -C "${S}" archive "${F}" | tar -x -C "${WORK}/fork-tree"
    EXTRA_ENV=("HA_SHARED_DIR=${WORK}/fork-tree")
    expect "(set-up: sync the fork's files)" 0
    EXTRA_ENV=()
    printf '# Pinned commit\n%s\n' "${F}" >"${P}/shared.lock"
    sed -E "s/@[0-9a-f]{40}/@${F}/" "${WORK}/ci.yml" >"${CI}"
    sed -E "s/@[0-9a-f]{40}/@${F}/" "${PUB}" >"${WORK}/publish.yml"
    cat "${WORK}/publish.yml" >"${PUB}"
    expect "--check fails on a fork's commit" 1 --check
    contains "it says the pin is not on main" "shared.lock pins ${F}, which is not on LinumIQ/ha-shared's main"
    expect "a sync from a fork's commit fails" 1
    EXTRA_ENV=("HA_SHARED_DIR=${WORK}/fork-tree")
    expect "with HA_SHARED_DIR the pin is not checked" 0 --check
    contains "and the note says so" "whether the pin is on LinumIQ/ha-shared's main is not checked"
    EXTRA_ENV=()

    expect "(set-up: back to main)" 0 --update "${C2}"
    EXTRA_ENV=("FAKE_ARCHIVE=${C1}")
    expect "--check refuses an archive of another commit" 2 --check
    contains "it names both commits" "the archive downloaded for ${C2} is of commit '${C1}': refused"
    expect "--update refuses it too" 2 --update "${C2}"
    EXTRA_ENV=("FAKE_ARCHIVE=tree")
    expect "--check refuses an archive without a commit id" 2 --check
    contains "it says so" "the archive downloaded for ${C2} is of commit '(none)': refused"
    EXTRA_ENV=("FAKE_ARCHIVE=${F}")
    expect "a sync refuses the fork's archive under main's commit" 2
    EXTRA_ENV=()
    if grep -qF -- '--v: 2;' "${css}"; then pass "the refused runs changed no copy"; else fail "the refused runs changed no copy"; fi

    # --- --update from a local checkout -----------------------------------------------------
    printf 'dirty\n' >>"${S}/app/integration_api.py"
    EXTRA_ENV=("HA_SHARED_DIR=${S}")
    expect "--update refuses a checkout with uncommitted changes" 2 --update
    git -C "${S}" checkout -q -- app/integration_api.py
    expect "--update pins the checkout's HEAD" 0 --update
    contains "the note says the commit is not checked here" "is not checked here (CI checks it: push it first)"
    expect "--update refuses another commit than HEAD" 2 --update "${C1}"
    EXTRA_ENV=()
    lock_is "shared.lock holds HEAD" "${C2}"
    expect "--check without HA_SHARED_DIR passes" 0 --check

    expect "an unknown option is a usage error" 2 --force
    expect "--check takes no argument" 2 --check "${C2}"
}

for wrapper in "$@"; do
    [[ -f "${wrapper}" ]] || { printf 'no such file: %s\n' "${wrapper}" >&2; exit 2; }
    run_wrapper_tests "$(cd "$(dirname "${wrapper}")" && pwd)/${wrapper##*/}"
done

printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
(( FAILED == 0 ))
