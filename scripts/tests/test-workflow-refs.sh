#!/usr/bin/env bash
# ==============================================================================
# Self-test of scripts/check-workflow-refs.sh against workflow files in a
# temporary directory. Needs bash, jq and mikefarah's yq v4 (GitHub's runners
# have it); no network. Exit 0 = every case passed.
#
#   bash scripts/tests/test-workflow-refs.sh
# ==============================================================================
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="${HERE}/../check-workflow-refs.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

PASSED=0 FAILED=0
pass() { PASSED=$((PASSED + 1)); printf 'ok      %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAILED  %s\n' "$1"; }
OUT=""
# expect <description> <wanted exit code> <command...>
expect() {
    local what="$1" want="$2" got=0
    shift 2
    OUT="$("$@" 2>&1)" || got=$?
    if [[ "${got}" == "${want}" ]]; then pass "${what}"; else fail "${what} (exit ${got}, wanted ${want}): ${OUT}"; fi
}
contains() { if grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: no '$2' in: ${OUT}"; fi; }

PIN=0123456789abcdef0123456789abcdef01234567
OTHER=1111111111111111111111111111111111111111
W="${WORK}/workflows"
GOOD="LinumIQ/ha-shared/.github/workflows/app-ci.yml@${PIN}"
# workflow <jobs block>: ci.yml with a good job, then the given lines.
workflow() {
    rm -rf "${W}"
    mkdir -p "${W}"
    {
        printf -- '---\nname: CI\non: push\njobs:\n'
        printf '  app:\n    uses: %s # shared.lock\n' "${GOOD}"
        printf '  local:\n    uses: ./.github/workflows/other.yml\n'
        printf '  lint:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/checkout@v4\n'
        printf '%s\n' "$1"
    } >"${W}/ci.yml"
}
# refused <case> <jobs block> <text the message must contain>
refused() {
    workflow "$2"
    expect "$1: refused" 1 bash "${CHECK}" "${W}" "${PIN}"
    contains "$1: named" "$3"
}

workflow ""
cp "${W}/ci.yml" "${WORK}/good.yml"
printf 'jobs:\n  publish:\n    uses: "LinumIQ/ha-shared/.github/workflows/app-publish.yml@%s"\n' "${PIN}" >"${W}/publish.yaml"
expect "the pin, a local workflow and actions pass" 0 bash "${CHECK}" "${W}" "${PIN}"
contains "the summary counts them (.yml and .yaml)" "3 in 2 files, all ./... or LinumIQ/ha-shared at ${PIN:0:12}"

refused "t1 a branch" "  x:
    uses: LinumIQ/ha-shared/.github/workflows/app-publish.yml@main" \
    'ci.yml: job x: uses "LinumIQ/ha-shared/.github/workflows/app-publish.yml@main" is neither'
refused "t2 the owner in another letter case" "  x:
    uses: linumiq/ha-shared/.github/workflows/app-publish.yml@${PIN}" \
    "job x: uses \"linumiq/ha-shared/.github/workflows/app-publish.yml@${PIN}\""
refused "t3 another owner" "  x:
    uses: someone/ha-shared/.github/workflows/app-publish.yml@${PIN}" "job x: uses \"someone/ha-shared/"
refused "t4 quoted, another commit" "  x:
    uses: \"LinumIQ/ha-shared/.github/workflows/app-publish.yml@${OTHER}\"" "@${OTHER}\" is neither"
refused "t8 an escaped dot" '  x:
    uses: "someone/ha-shared/\x2egithub/workflows/app-publish.yml@main"' \
    'job x: uses "someone/ha-shared/.github/workflows/app-publish.yml@main"'
refused "t9 an escaped line break" '  x:
    uses: "someone/ha-shared/.git\
      hub/workflows/app-publish.yml@main"' \
    'job x: uses "someone/ha-shared/.github/workflows/app-publish.yml@main"'
refused "a folded block scalar" "  x:
    uses: >-
      someone/ha-shared/.github/workflows/app-publish.yml@main" 'job x: uses "someone/ha-shared/'
refused "a literal block scalar of the pin (a line break at the end)" "  x:
    uses: |
      ${GOOD}" "job x: uses \"${GOOD}\\n\""
refused "an alias" "  y:
    runs-on: ubuntu-latest
    env:
      R: &ref someone/ha-shared/.github/workflows/app-publish.yml@main
    steps:
      - run: true
  x:
    uses: *ref" 'job x: uses "someone/ha-shared/.github/workflows/app-publish.yml@main"'
refused "an escaped key" '  x:
    "us\x65s": someone/ha-shared/.github/workflows/app-publish.yml@main' 'job x: uses "someone/'
refused "a key twice" "  x:
    uses: someone/ha-shared/.github/workflows/app-publish.yml@main
    uses: ${GOOD}" "ci.yml: a key appears twice in one mapping"
refused "a merge key" "  y: &base
    uses: ${GOOD}
  x:
    <<: *base
    uses: someone/ha-shared/.github/workflows/app-publish.yml@main" "ci.yml: a merge key (<<)"
refused "an empty uses" "  x:
    uses:" "job x: uses is not a plain string (!!null)"
refused "a list" "  x:
    uses: [a]" "job x: uses is not a plain string (!!seq)"
refused "another tag" "  x:
    uses: !!binary c29tZW9uZQ==" "job x: uses is not a plain string (!!binary)"
refused "invalid YAML" "  x: [" "ci.yml: not readable as YAML"

workflow "  z:
    runs-on: ubuntu-latest
    env:
      P: &pin ${GOOD}
    steps:
      - run: true
  x:
    uses: >-
      ${GOOD}
  y:
    uses: *pin"
expect "a folded block scalar and an alias of the pin pass (GitHub reads the pin)" 0 bash "${CHECK}" "${W}" "${PIN}"

workflow ""
printf -- '---\njobs:\n  x:\n    uses: ./.github/workflows/a.yml\n---\njobs:\n  y:\n    uses: someone/x/.github/workflows/y.yml@1\n' \
    >"${W}/two.yml"
expect "a second YAML document is checked too" 1 bash "${CHECK}" "${W}" "${PIN}"
contains "it is named" 'two.yml: job y: uses "someone/x/.github/workflows/y.yml@1"'

workflow ""
expect "a short commit is a usage error" 2 bash "${CHECK}" "${W}" "${PIN:0:7}"
expect "a missing folder is a usage error" 2 bash "${CHECK}" "${WORK}/nothing" "${PIN}"
mkdir -p "${WORK}/bin"
printf '#!/bin/sh\necho "yq 3.4.3"\n' >"${WORK}/bin/yq"
chmod +x "${WORK}/bin/yq"
expect "another yq is refused" 2 env PATH="${WORK}/bin:${PATH}" bash "${CHECK}" "${W}" "${PIN}"
contains "it says which yq is needed" "is not mikefarah/yq v4"

printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
(( FAILED == 0 ))
