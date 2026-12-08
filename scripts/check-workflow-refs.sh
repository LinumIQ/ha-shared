#!/usr/bin/env bash
# ==============================================================================
# Checks every reference to a reusable workflow in a product repository the
# way GitHub reads it: each workflow file is parsed with mikefarah's yq (v4,
# on GitHub's runners), anchors and aliases are resolved (explode), and the
# `uses` of every job must be a workflow of the repository itself (./...) or
# exactly
#   LinumIQ/ha-shared/.github/workflows/<file>@<commit>
# A file that is not valid YAML, that has a duplicate key or a merge key
# (<<), or a job whose `uses` is not a plain string, fails too: YAML parsers
# differ there. Steps' `uses` (actions) are not looked at.
#
# The products' scripts/sync-shared.sh --check makes the same check on the
# text (it needs no yq on a developer's machine) and refuses what text cannot
# judge (escapes, aliases, block scalars); this check is the authority. CI:
# app-ci.yml, job "shared", with ha-shared checked out at the pin.
#
#   bash scripts/check-workflow-refs.sh <.github/workflows folder> <commit>
#
# Exit 0 = every reference is allowed, 1 = not (each one named), 2 = usage
# error, missing folder or no yq v4.
# ==============================================================================
set -euo pipefail
export LC_ALL=C

die() { printf '%s\n' "$*" >&2; exit 2; }
(( $# == 2 )) || die "usage: ${0##*/} <.github/workflows folder> <commit>"
DIR="$1" SHA="$2"
[[ -d "${DIR}" ]] || die "no such folder: ${DIR}"
[[ "${SHA}" =~ ^[0-9a-f]{40}$ ]] || die "not a full commit id (40 hex digits): '${SHA}'"
command -v jq >/dev/null || die "jq is needed"
command -v yq >/dev/null || die "yq (mikefarah/yq v4) is needed"
[[ "$(yq --version 2>&1)" =~ mikefarah.*version\ v?4\. ]] || die "yq is not mikefarah/yq v4: $(yq --version 2>&1)"

ERR="$(mktemp)"
trap 'rm -f "${ERR}"' EXIT
WANT_RE="^LinumIQ/ha-shared/\\.github/workflows/[A-Za-z0-9._-]+@${SHA}\$"

# The maps with a key twice, and the merge keys, per document.
DUPLICATES='[.. | select(tag == "!!map") | select((keys | length) != (keys | unique | length))] | length'
MERGES='[.. | select(tag == "!!map") | keys | .[] | select(tag == "!!merge" or . == "<<")] | length'
# One JSON object per `uses` key of a job: job, YAML tag, value.
USES='explode(.) | .jobs | select(tag == "!!map") | to_entries | .[] | .key as $job | .value
      | select(tag == "!!map") | to_entries | .[] | select(.key == "uses")
      | {"job": $job, "tag": (.value | tag), "uses": .value}'

bad=0 files=0 refs=0
for file in "${DIR}"/*.yml "${DIR}"/*.yaml; do
    [[ -f "${file}" ]] || continue
    files=$((files + 1))
    name="${file##*/}"
    if ! counts="$(yq "${DUPLICATES}" "${file}" 2>"${ERR}")"; then
        printf '%s: not readable as YAML: %s\n' "${name}" "$(cat "${ERR}")"
        bad=1
        continue
    fi
    if grep -qv '^0$' <<<"${counts}"; then
        printf '%s: a key appears twice in one mapping (YAML parsers differ there)\n' "${name}"
        bad=1
    fi
    if grep -qv '^0$' <<<"$(yq "${MERGES}" "${file}" 2>/dev/null)"; then
        printf '%s: a merge key (<<) (GitHub does not read them as yq does)\n' "${name}"
        bad=1
    fi
    if ! found="$(yq -o=json -I=0 "${USES}" "${file}" 2>"${ERR}")"; then
        printf '%s: the jobs cannot be read: %s\n' "${name}" "$(cat "${ERR}")"
        bad=1
        continue
    fi
    while IFS= read -r ref; do
        [[ -n "${ref}" ]] || continue
        refs=$((refs + 1))
        job="$(jq -r '.job | tostring' <<<"${ref}")"
        tag="$(jq -r '.tag' <<<"${ref}")"
        shown="$(jq -c '.uses' <<<"${ref}")"
        if [[ "${tag}" != '!!str' ]]; then
            printf '%s: job %s: uses is not a plain string (%s): %s\n' "${name}" "${job}" "${tag}" "${shown}"
            bad=1
            continue
        fi
        value="$(jq -j '.uses' <<<"${ref}"; printf x)"
        value="${value%x}"
        [[ "${value}" == ./* || "${value}" =~ ${WANT_RE} ]] && continue
        printf '%s: job %s: uses %s is neither ./... nor LinumIQ/ha-shared/.github/workflows/<file>@%s (shared.lock)\n' \
            "${name}" "${job}" "${shown}" "${SHA:0:12}"
        bad=1
    done <<<"${found}"
done
if (( bad )); then
    printf 'Every job-level uses: must be ./... or LinumIQ/ha-shared/.github/workflows/<file>@<shared.lock>, written plainly.\n' >&2
    exit 1
fi
printf 'Workflow references as GitHub reads them: %d in %d files, all ./... or LinumIQ/ha-shared at %s.\n' \
    "${refs}" "${files}" "${SHA:0:12}"
