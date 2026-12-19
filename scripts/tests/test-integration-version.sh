#!/usr/bin/env bash
# ==============================================================================
# Self-test of the version check in .github/workflows/integration-ci.yml: the
# step "Check the manifest, the app version and the tag" (id: version) of the
# job `version`. Its script is cut out of the workflow file as it is and run
# the way a runner runs a bash step (bash --noprofile --norc -eo pipefail),
# with the step's environment (DOMAIN, APP, REF_TYPE, REF_NAME), in small
# product repositories in a temporary directory. The inputs, the step's
# environment and the job's wiring are read from the workflow with yq; the
# reading of config.yaml and the version rule are compared with
# app-publish.yml. Needs bash, awk, jq and mikefarah's yq v4 (GitHub's runners
# have it); no network. Exit 0 = every case passed.
#
#   bash scripts/tests/test-integration-version.sh
# ==============================================================================
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKFLOW="${HERE}/../../.github/workflows/integration-ci.yml"
PUBLISH="${HERE}/../../.github/workflows/app-publish.yml"
command -v jq >/dev/null || { echo "jq is needed" >&2; exit 2; }
if ! command -v yq >/dev/null || [[ ! "$(yq --version 2>&1)" =~ mikefarah.*version\ v?4\. ]]; then
    echo "mikefarah/yq v4 is needed (GitHub's runners have it)" >&2
    exit 2
fi
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

PASSED=0 FAILED=0
pass() { PASSED=$((PASSED + 1)); printf 'ok      %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAILED  %s\n' "$1"; }

# --- the step's script ------------------------------------------------------------
# extract <id> <n> <workflow>: the block scalar after "run: |" of the n-th step
# that has "id: <id>", with its indentation removed (it ends at the first
# non-blank line indented no deeper than the "run:" key).
extract() {
    awk -v id="$1" -v want="$2" '
        /^ *- name: / { in_step = 0 }
        $0 ~ "^ *id: " id " *$" { if (++seen == want) in_step = 1; next }
        in_step && !in_run && /^ *run: \|$/ { in_run = 1; match($0, /^ */); key = RLENGTH; next }
        in_run {
            if ($0 ~ /^ *$/) { print ""; next }
            match($0, /^ */)
            if (RLENGTH <= key) exit
            if (!body) body = RLENGTH
            print substr($0, body + 1)
        }
    ' "$3"
}
extract version 1 "${WORKFLOW}" >"${WORK}/version.sh"
if grep -q '^status=0$' "${WORK}/version.sh" && grep -q '^exit "${status}"$' "${WORK}/version.sh"; then
    pass "the step's script is found in integration-ci.yml ($(wc -l <"${WORK}/version.sh") lines)"
else
    fail "the step's script is not found in ${WORKFLOW}"
    printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
    exit 1
fi
# both <case> <text> <app-publish.yml step id>: the text is in the step's script
# and in that step of app-publish.yml.
both() {
    if grep -qF -- "$2" "${WORK}/version.sh" && extract "$3" 1 "${PUBLISH}" | grep -qF -- "$2"; then
        pass "$1"
    else
        fail "$1: '$2' is not in both"
    fi
}
both "config.yaml's version is read with the yq expression of app-publish.yml's \"The version on main now\"" \
    "yq e -N -M '.version' -o=json -I=0" main
both "the version rule is app-publish.yml's (\"Decode and check the values\"): an image tag" \
    "[0-9A-Za-z][0-9A-Za-z._-]{0,127}" normalize

# --- the wiring: the inputs, the step and the job, as GitHub reads them -----------
yaml() { yq e -N -M -o=json -I=0 "$1" "${WORKFLOW}"; }
wiring() { if jq -e "$2" >/dev/null <<<"$3"; then pass "$1"; else fail "$1: $3"; fi; }
wiring "the input app is required, a string, without a default" \
    '.required == true and .type == "string" and (has("default") | not)' "$(yaml '.on.workflow_call.inputs.app')"
wiring "the input domain is required, a string" \
    '.required == true and .type == "string"' "$(yaml '.on.workflow_call.inputs.domain')"
wiring "the step's environment: DOMAIN, APP, REF_TYPE, REF_NAME from the inputs and the ref" \
    '. == {"DOMAIN": "${{ inputs.domain }}", "APP": "${{ inputs.app }}",
           "REF_TYPE": "${{ github.ref_type }}", "REF_NAME": "${{ github.ref_name }}"}' \
    "$(yaml '.jobs.version.steps[] | select(.id == "version") | .env')"
wiring "the job and the step run on every event and fail the run (no if:, no continue-on-error)" \
    '. == {"job_if": null, "job_coe": null, "step_if": null, "step_coe": null}' \
    "$(yaml '{"job_if": .jobs.version.if, "job_coe": .jobs.version["continue-on-error"],
              "step_if": (.jobs.version.steps[] | select(.id == "version") | .if),
              "step_coe": (.jobs.version.steps[] | select(.id == "version") | .["continue-on-error"])}')"
wiring "the step runs in bash, the workflow's default shell" \
    '.shell == "bash" and .step_shell == null' \
    "$(yaml '{"shell": .defaults.run.shell,
              "step_shell": (.jobs.version.steps[] | select(.id == "version") | .shell)}')"

# --- a stand-in product -----------------------------------------------------------
REPO="${WORK}/repo"
M=custom_components/demo_domain/manifest.json
C=demo-app/config.yaml
# product <manifest.json> <config.yaml>: a new repository with these two files
# ("-" leaves the file out).
product() {
    rm -rf "${REPO}"
    mkdir -p "${REPO}/custom_components/demo_domain" "${REPO}/demo-app"
    [[ "$1" == - ]] || printf '%s' "$1" >"${REPO}/${M}"
    [[ "$2" == - ]] || printf '%s' "$2" >"${REPO}/${C}"
}
# manifest <JSON value of version>
manifest() { printf '{\n  "domain": "demo_domain",\n  "name": "Demo",\n  "version": %s\n}\n' "$1"; }
# config <the value after "version: ">
config() {
    printf 'name: Demo\nversion: %s\nslug: demo\ndescription: A stand-in app\n' "$1"
    printf 'arch:\n  - amd64\n  - aarch64\noptions:\n  log_level: info\n'
}
# pair <manifest version> <config.yaml version>: both as plain strings.
pair() { product "$(manifest "\"$1\"")" "$(config "\"$2\"")"; }

OUT="" STATUS=0
# run <input app> <ref type> <ref name> [<input domain>]: the step in the stand-in product.
run() {
    STATUS=0
    OUT="$(cd "${REPO}" && env DOMAIN="${4-demo_domain}" APP="$1" REF_TYPE="$2" REF_NAME="$3" \
        bash --noprofile --norc -eo pipefail "${WORK}/version.sh" 2>&1)" || STATUS=$?
}
is() { if [[ "${STATUS}" == "$2" ]]; then pass "$1"; else fail "$1 (exit ${STATUS}, wanted $2): ${OUT}"; fi; }
says() { if grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: no '$2' in: ${OUT}"; fi; }
lacks() { if ! grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: '$2' in: ${OUT}"; fi; }
# error <case> <text>...: one ::error line holds every text.
error() {
    local what="$1" line text found
    shift
    while IFS= read -r line; do
        [[ "${line}" == ::error* ]] || continue
        found=1
        for text in "$@"; do
            [[ "${line}" == *"${text}"* ]] || found=0
        done
        if ((found)); then
            pass "${what}"
            return
        fi
    done <<<"${OUT}"
    fail "${what}: no ::error line with$(printf " '%s'" "$@") in: ${OUT}"
}
errors() {
    local n
    n="$(grep -c '^::error' <<<"${OUT}" || true)"
    if [[ "${n}" == "$2" ]]; then pass "$1"; else fail "$1: ${n} ::error lines, wanted $2: ${OUT}"; fi
}
# alone <case>: the output is one line (an input refusal: no file was read).
alone() {
    if [[ "$(wc -l <<<"${OUT}")" == 1 ]]; then pass "$1"; else fail "$1: more than one line: ${OUT}"; fi
}
# no_command <case>: no line but an ::error starts a workflow command (a value
# with a line break cannot write one).
no_command() {
    if grep -v '^::error' <<<"${OUT}" | grep -q '^::'; then fail "$1: ${OUT}"; else pass "$1"; fi
}

# --- equal numbers ----------------------------------------------------------------------
pair 3.1.0 3.1.0
run demo-app branch main
is "equal numbers, a push to a branch: passes" 0
says "it names the manifest's version" "manifest: ${M}, version 3.1.0"
says "it names the app's version" "app: ${C}, version 3.1.0"
run demo-app branch 7/merge
is "equal numbers, a pull request: passes" 0
pair 3.0.2 3.0.2
run demo-app branch main
is "equal numbers, another version: passes" 0
for value in '"3.1.0"' "'3.1.0'" '3.1.0' '"3.1.0"  # the release'; do
    product "$(manifest '"3.1.0"')" "$(config "${value}")"
    run demo-app branch main
    is "version: ${value} reads as 3.1.0" 0
done
V128="1$(printf 'a%.0s' {1..127})"
pair "${V128}" "${V128}"
run demo-app branch main
is "a version of 128 characters (the longest image tag): passes" 0

# --- different numbers: compared, and each pair fails -----------------------------------
# manifest version, config.yaml version
for p in "3.1.0 3.0.2" "3.0.2 3.1.0" "3.0.2 3.0.3" "3.0.3 3.0.2" "4.1.0 3.1.0" "3.1 3.1.0" "3.1.0 3.1" \
    "3.1.0 3.1.0.1" "3.1.0.1 3.1.0" "3.1.0 v3.1.0" "v3.1.0 3.1.0" "3.1.0 3.1.0-1" "3.1.0 3.1.0b1"; do
    read -r m c <<<"${p}"
    pair "${m}" "${c}"
    run demo-app branch main
    is "manifest ${m}, config.yaml ${c}: fails" 1
    error "manifest ${m}, config.yaml ${c}: the error names both files and both numbers" \
        "version ${c} in ${C} differs from version ${m} in ${M}"
done
pair 3.1.0 3.0.2
run demo-app branch main
errors "different numbers: it is the only error" 1
run demo-app branch 7/merge
is "different numbers, a pull request: fails" 1
run demo-app tag v3.1.0
is "different numbers, the tag of the manifest's version: fails" 1
error "the error names both files and both numbers (on a tag)" \
    "version 3.0.2 in ${C} differs from version 3.1.0 in ${M}"
errors "on a tag: it is the only error (the tag is compared with the manifest)" 1
product "$(manifest '"3.1.0"')" "$(config '3.0.2')"
run demo-app branch main
is "version: 3.0.2 (plain) against 3.1.0: fails" 1

# --- a version that is no plain string: refused, not compared -------------------------
# refused_m <case> <manifest JSON value> <config.yaml value> <text of the error>
refused_m() {
    product "$(manifest "$2")" "$(config "$3")"
    run demo-app branch main
    is "manifest $1: fails" 1
    error "manifest $1: refused" "::error file=${M}::version is " "$4"
    lacks "manifest $1: not compared" "differs"
    no_command "manifest $1: no workflow command from the value"
}
refused_m "version 3.1 (a JSON number)" '3.1' '"3.1"' "'3.1' (as JSON), not a string"
refused_m "version true" 'true' '"3.1.0"' "'true' (as JSON), not a string"
refused_m "version \"3.1.0 \" (a blank after)" '"3.1.0 "' '"3.1.0"' "'\"3.1.0 \"' (as JSON), not a version"
refused_m "version \" 3.1.0\" (a blank before)" '" 3.1.0"' '"3.1.0"' "'\" 3.1.0\"' (as JSON), not a version"
refused_m "version with a line break after" '"3.1.0\n"' '"3.1.0"' "'\"3.1.0\\n\"' (as JSON), not a version"
refused_m "version with a line break and a workflow command" '"3.1.0\n::warning::from the manifest"' '"3.1.0"' \
    "'\"3.1.0\\n::warning::from the manifest\"' (as JSON), not a version"
refused_m "version latest" '"latest"' '"3.1.0"' "'\"latest\"' (as JSON), not a version"
refused_m "version 3.1.0+1 (no + in an image tag)" '"3.1.0+1"' '"3.1.0"' "not a version"
refused_m "version .3.1.0 (a leading dot)" '".3.1.0"' '"3.1.0"' "not a version"
refused_m "version -3.1.0 (a leading dash)" '"-3.1.0"' '"3.1.0"' "not a version"
refused_m "version of 129 characters" "\"${V128}a\"" "\"${V128}\"" "not a version"
product "$(manifest '"3.1.0\n"')" "$(config '"3.1.0"')"
run demo-app tag v3.1.0
is "manifest version with a line break, its tag: fails" 1
lacks "the tag is not said to match" "matches"

# refused_c <case> <config.yaml version line> <text of the error>
refused_c() {
    product "$(manifest '"3.1.0"')" "$(printf 'name: Demo\n%s\nslug: demo\n' "$2")"
    run demo-app branch main
    is "config.yaml $1: fails" 1
    error "config.yaml $1: refused" "::error file=${C}::the version in ${C} is " "$3"
    lacks "config.yaml $1: not compared" "differs"
    no_command "config.yaml $1: no workflow command from the value"
}
refused_c "version: 3.10 (unquoted, a number)" 'version: 3.10' "'3.10' (as JSON), not a string"
refused_c "version: 3 (unquoted, a number)" 'version: 3' "'3' (as JSON), not a string"
refused_c "version: 010 (unquoted, a number)" 'version: 010' "'10' (as JSON), not a string"
refused_c "version: \"3.1.0 \" (a blank after)" 'version: "3.1.0 "' "'\"3.1.0 \"' (as JSON), not a version"
refused_c "version: \" 3.1.0\" (a blank before)" 'version: " 3.1.0"' "'\" 3.1.0\"' (as JSON), not a version"
refused_c "version: \"3.1.0\\n\" (a line break)" 'version: "3.1.0\n"' "'\"3.1.0\\n\"' (as JSON), not a version"
refused_c "version with a line break and a workflow command" 'version: "3.1.0\n::warning::from config.yaml"' \
    "'\"3.1.0\\n::warning::from config.yaml\"' (as JSON), not a version"
refused_c "version: latest" 'version: latest' "'\"latest\"' (as JSON), not a version"
refused_c "in two YAML documents" $'version: "3.1.0"\n---\nversion: "3.1.0"' \
    "\$'\"3.1.0\"\\n\"3.1.0\"' (as JSON), more than one value"
product "$(manifest '"3.10"')" "$(config '3.10')"
run demo-app branch main
is "version: 3.10 (unquoted) against \"3.10\": fails" 1

# --- config.yaml without a version --------------------------------------------------------
product "$(manifest '"3.1.0"')" -
run demo-app branch main
is "no config.yaml in the app folder: fails" 1
error "the error names both files and the manifest's version" "${C} is missing" "version 3.1.0 in ${M}"
run other-app branch main
is "an app folder that does not exist: fails" 1
error "the error names its config.yaml" "other-app/config.yaml is missing"
product "$(manifest '"3.1.0"')" $'name: Demo\nslug: demo\n'
run demo-app branch main
is "no version in config.yaml: fails" 1
error "the error names both files and the manifest's version" "${C} has no version" "version 3.1.0 in ${M}"
product "$(manifest '"3.1.0"')" $'name: Demo\nversion:\nslug: demo\n'
run demo-app branch main
is "version: without a value: fails" 1
error "it is named as missing" "${C} has no version"
product "$(manifest '"3.1.0"')" $'name: Demo\nversion: ""\nslug: demo\n'
run demo-app branch main
is "version: \"\" (an empty string): fails" 1
error "it is named as missing" "${C} has no version"
product "$(manifest '"3.1.0"')" $'name: Demo\noptions:\n  version: "3.1.0"\n'
run demo-app branch main
is "a version below another key only: fails" 1
error "it is named as missing" "${C} has no version"
product "$(manifest '"3.1.0"')" ''
run demo-app branch main
is "an empty config.yaml: fails" 1
error "it is named as missing" "${C} has no version"
product "$(manifest '"3.1.0"')" $'Demo app\n'
run demo-app branch main
is "a config.yaml that is one plain scalar (yq prints nothing): fails" 1
error "it is named as missing" "${C} has no version"
product "$(manifest '"3.1.0"')" $'name: Demo\nversion: [3.1.0\n'
run demo-app branch main
is "a config.yaml that is not YAML: fails" 1
error "the error says yq cannot read it" "yq cannot read ${C}" "version 3.1.0 in ${M}"

# --- the tag ----------------------------------------------------------------------------
pair 3.1.0 3.1.0
run demo-app tag v3.1.0
is "tag v<version>, equal numbers: passes" 0
says "it says the tag matches" "tag v3.1.0 matches the manifest"
run demo-app tag v3.0.2
is "another v* tag: fails" 1
error "the error names the tag and the version" "tag v3.0.2 is not v3.1.0"
run demo-app tag v3.1.0.1
is "tag v3.1.0.1 against 3.1.0: fails" 1
run demo-app tag vnext
is "a v* tag that is no version: fails" 1
error "the error names the tag" "tag vnext is not v3.1.0"
run demo-app tag 3.0.2
is "a tag that does not start with v: not compared" 0
lacks "nothing is said about it" "tag 3.0.2"
run demo-app branch v3.0.2
is "a branch whose name starts with v: not compared" 0
lacks "nothing is said about it" "v3.0.2"

# --- the inputs: refused before any file is read -----------------------------------------
# In a valid product: reading the manifest would print "manifest: ...".
pair 3.1.0 3.1.0
run "" branch main
is "app empty: refused" 1
error "app empty: named as empty" "input app is empty"
alone "app empty: nothing is read (the refusal is the only output)"
run "" tag v3.0.2
is "app empty, another v* tag: refused all the same" 1
alone "app empty, a tag: nothing is read"
for value in ../demo-app demo-app/ custom_components/demo_domain /demo-app .github -demo "   " "demo app" \
    $'demo-app\n'; do
    run "${value}" branch main
    shown="$(printf '%q' "${value}")"
    is "app ${shown}: refused" 1
    error "app ${shown}: named as not a folder name" "is not a folder name of the repository"
    alone "app ${shown}: nothing is read (the refusal is the only output)"
done
run $'demo-app\n::warning::injected' branch main
is "app with a line break and a workflow command: refused" 1
alone "app with a line break: the refusal stays on one line"
says "the value is shown quoted" $'input app $\'demo-app\\n::warning::injected\' is not a folder name'
for value in "" Demo_domain demo-domain _demo demo/domain ../demo_domain " demo_domain" $'demo_domain\n' \
    $'demo_domain\n::warning::injected'; do
    run demo-app branch main "${value}"
    shown="$(printf '%q' "${value}")"
    is "domain ${shown}: refused" 1
    error "domain ${shown}: named as not a domain" "is not an integration domain"
    alone "domain ${shown}: nothing is read (the refusal is the only output)"
done
run "../x" branch main "Demo"
is "domain and app both wrong: refused" 1
errors "both are named" 2
lacks "nothing is read" "manifest"

# --- the checks of the manifest ---------------------------------------------------------
product '{"domain": "other_domain", "version": "3.1.0"}' "$(config '"3.1.0"')"
run demo-app branch main
is "the manifest names another domain: fails" 1
error "the error names both domains" "domain is '\"other_domain\"' (as JSON), not 'demo_domain'"
product '{"version": "3.1.0"}' "$(config '"3.1.0"')"
run demo-app branch main
is "the manifest names no domain: fails" 1
error "the error says so" "domain is 'null' (as JSON), not 'demo_domain'"
product '{"domain": "demo_domain\n::warning::from the domain", "version": "3.1.0"}' "$(config '"3.1.0"')"
run demo-app branch main
is "a domain with a line break and a workflow command: fails" 1
no_command "the domain writes no workflow command"

pair 3.1.0 3.1.0
printf 'notes\n' >"${REPO}/custom_components/README.md"
run demo-app branch main
is "a file next to the folder under custom_components/: passes (only folders count)" 0
pair 3.1.0 3.1.0
mkdir -p "${REPO}/custom_components/second"
run demo-app branch main
is "a second folder under custom_components/: fails" 1
error "the error names the folders" "custom_components/ must hold exactly one folder, demo_domain; found: demo_domain second"
pair 3.1.0 3.1.0
mkdir -p "${REPO}/custom_components/second"$'\n'"::warning::from a folder name"
run demo-app branch main
is "a second folder with a line break in its name: fails" 1
error "the error names it quoted" "found: demo_domain \$'second\\n::warning::from a folder name'"
no_command "the folder name writes no workflow command"
pair 3.1.0 3.1.0
rm -rf "${REPO}/custom_components"
run demo-app branch main
is "no custom_components/: fails" 1
error "the error says so" "custom_components/ must hold exactly one folder, demo_domain; found: ''"
pair 3.1.0 3.1.0
mv "${REPO}/custom_components/demo_domain" "${REPO}/custom_components/other_domain"
run demo-app branch main
is "one folder with another name: fails" 1
error "the error names it" "custom_components/ must hold exactly one folder, demo_domain; found: other_domain"

product '{"domain": "demo_domain"}' "$(config '"3.1.0"')"
run demo-app branch main
is "no version in the manifest: fails" 1
error "the error says so" "version is missing"
lacks "the app's version is not compared with a missing one" "differs"
product '{"domain": "demo_domain"}' -
run demo-app branch main
is "no version in the manifest and no config.yaml: fails" 1
error "both are named" "${C} is missing: the app's version cannot be compared with the version in ${M}"
product '{"domain": "demo_domain", "version": ""}' "$(config '"3.1.0"')"
run demo-app tag v3.1.0
is "version \"\" in the manifest: fails" 1
error "it is named as missing" "version is missing"
lacks "the tag is not compared with a missing version" "tag v3.1.0"
# not_object <case> <manifest.json>
not_object() {
    product "$2" "$(config '"3.1.0"')"
    run demo-app branch main
    is "a manifest that is $1: fails" 1
    error "a manifest that is $1: named as not one JSON object" "::error file=${M}::not readable as one JSON object"
}
not_object "not JSON" '{"domain": '
not_object "a JSON array" '[{"domain": "demo_domain", "version": "3.1.0"}]'
not_object "two JSON objects" '{"domain": "demo_domain", "version": "3.1.0"} {"domain": "demo_domain", "version": "3.1.0"}'
not_object "empty" ''

product '{"domain": "other_domain", "version": "3.1.0"}' "$(config '"3.0.2"')"
mkdir -p "${REPO}/custom_components/second"
run demo-app tag v9.9.9
is "folders, domain, app's version and tag wrong at once: fails" 1
errors "one run reports all four" 4

printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
(( FAILED == 0 ))
