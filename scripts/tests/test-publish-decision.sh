#!/usr/bin/env bash
# ==============================================================================
# Self-test of the publication decision in .github/workflows/app-publish.yml:
# the step "Decide what to publish" (id: registry) with a fake curl first on
# PATH that answers the GHCR token endpoint and the manifest HEAD per package
# from a scenario, and the step "Main still names this version" (id:
# main-now, in the build and the manifest job) against a local git repository
# standing in for the product's. Each step's script is cut out of the
# workflow file as it is and run the way a runner runs a bash step (bash
# --noprofile --norc -eo pipefail). Needs bash, awk, jq, git; no network.
# Exit 0 = every case passed.
#
#   bash scripts/tests/test-publish-decision.sh
#
# Scenario of a package: "<auth token> <auth HEAD> <anon token> <anon HEAD>",
# each an HTTP status ("-" = must not be asked; 000 = connection failure).
# ==============================================================================
set -euo pipefail
export LC_ALL=C

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKFLOW="${HERE}/../../.github/workflows/app-publish.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

PASSED=0 FAILED=0
pass() { PASSED=$((PASSED + 1)); printf 'ok      %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAILED  %s\n' "$1"; }

# --- the steps' scripts ------------------------------------------------------------
# extract <id> <n>: the block scalar after "run: |" of the n-th step that has
# "id: <id>", with its indentation removed (it ends at the first non-blank
# line indented no deeper than the "run:" key).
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
    ' "${WORKFLOW}"
}
extract registry 1 >"${WORK}/decide.sh"
extract main-now 1 >"${WORK}/main-now.sh"
extract main-now 2 >"${WORK}/main-now-manifest.sh"
if grep -q '^state() {' "${WORK}/decide.sh" && grep -q 'publish=true' "${WORK}/decide.sh"; then
    pass "the step's script is found in app-publish.yml ($(wc -l <"${WORK}/decide.sh") lines)"
else
    fail "the step's script is not found in ${WORKFLOW}"
    printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
    exit 1
fi

# --- fake curl ----------------------------------------------------------------------
# Logs each request to CALLS ("token|head <repository> auth|anon") and its
# arguments to ARGV.
mkdir -p "${WORK}/bin"
cat >"${WORK}/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
out="" fmt="" url="" cfg="" headers=""
while (($#)); do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        -w) fmt="$2"; shift 2 ;;
        -H) if [[ "$2" == @* ]]; then headers+="$(cat "${2#@}")"$'\n'; else headers+="$2"$'\n'; fi; shift 2 ;;
        --max-time) shift 2 ;;
        --config) [[ "$2" == - ]] && cfg="$(cat)"; shift 2 ;;
        -sS | -I) shift ;;
        -*) echo "fake curl: unexpected option $1" >&2; exit 98 ;;
        *) url="$1"; shift ;;
    esac
done
printf '%s\n' "$*" >>"${ARGV}"
[[ "${fmt}" == '%{http_code}' ]] || { echo "fake curl: -w ${fmt}" >&2; exit 98; }
if [[ -n "${cfg}" && "${cfg}" != "user = \"${REGISTRY_USER}:${REGISTRY_TOKEN}\"" ]]; then
    echo "fake curl: unexpected config on stdin: ${cfg}" >&2
    exit 98
fi
case "${url}" in
    https://ghcr.io/token\?service=ghcr.io\&scope=repository:*:pull)
        repo="${url#*scope=repository:}"; repo="${repo%:pull}"; kind=token ;;
    "https://ghcr.io/v2/"*"/manifests/${VERSION}")
        repo="${url#https://ghcr.io/v2/}"; repo="${repo%/manifests/*}"; kind=head ;;
    *) echo "fake curl: unexpected URL ${url}" >&2; exit 98 ;;
esac
var="SCENARIO_$(tr -c 'A-Za-z0-9\n' '_' <<<"${repo}")"
read -r auth_token auth_head anon_token anon_head <<<"${!var:?fake curl: no scenario for ${repo}}"
if [[ "${kind}" == token ]]; then
    if [[ -n "${cfg}" ]]; then who=auth status="${auth_token}"; else who=anon status="${anon_token}"; fi
    [[ "${status}" != 200 ]] || printf '{"token":"t-%s"}' "${who}" >"${out}"
else
    case "${headers}" in
        *"Authorization: Bearer t-auth"*) who=auth status="${auth_head}" ;;
        *"Authorization: Bearer t-anon"*) who=anon status="${anon_head}" ;;
        *) echo "fake curl: HEAD without a token" >&2; exit 98 ;;
    esac
    [[ "${headers}" == *"Accept: application/vnd.oci.image.index.v1+json"* ]] || { echo "fake curl: no Accept" >&2; exit 98; }
fi
printf '%s %s %s\n' "${kind}" "${repo}" "${who}" >>"${CALLS}"
[[ "${status}" != - ]] || { echo "fake curl: ${kind} ${who} for ${repo} must not be asked" >&2; exit 98; }
printf '%s' "${status}"
[[ "${status}" != 000 ]] || exit 7
FAKE
chmod +x "${WORK}/bin/curl"

# --- running a case -------------------------------------------------------------------
export VERSION=1.2.3 APP=demo-app IMAGE_NAME=app-demo REGISTRY_PREFIX=ghcr.io/linumiq
export ARCHITECTURES='["amd64","aarch64"]' REGISTRY_USER=linumiq REGISTRY_TOKEN=ghs_fake-write-token
M=linumiq/app-demo A=linumiq/amd64-app-demo B=linumiq/aarch64-app-demo
OUT="" STATUS=0

# run <main version> <complete> <manifest scenario> <amd64 scenario> <aarch64 scenario>
run() {
    : >"${WORK}/output"
    : >"${WORK}/calls"
    : >"${WORK}/argv"
    STATUS=0
    OUT="$(env PATH="${WORK}/bin:${PATH}" GITHUB_OUTPUT="${WORK}/output" CALLS="${WORK}/calls" ARGV="${WORK}/argv" \
        MAIN_VERSION="$1" COMPLETE="$2" \
        SCENARIO_linumiq_app_demo="$3" SCENARIO_linumiq_amd64_app_demo="$4" SCENARIO_linumiq_aarch64_app_demo="$5" \
        bash --noprofile --norc -eo pipefail "${WORK}/decide.sh" 2>&1)" || STATUS=$?
}
output() { sed -n "s/^$1=//p" "${WORK}/output"; }
# check <case> <exit status> <publish> <arch skips JSON> <manifest skip>
check() {
    local what="$1" problems=""
    [[ "${STATUS}" == "$2" ]] || problems+=" exit ${STATUS} (wanted $2);"
    [[ "$(output publish)" == "$3" ]] || problems+=" publish='$(output publish)' (wanted '$3');"
    [[ "$(output arch_skip_existing)" == "$4" ]] || problems+=" arch skips '$(output arch_skip_existing)' (wanted '$4');"
    [[ "$(output manifest_skip_existing)" == "$5" ]] || problems+=" manifest skip '$(output manifest_skip_existing)' (wanted '$5');"
    if grep -qF -- "${REGISTRY_TOKEN}" "${WORK}/argv"; then problems+=" the token is in curl's argv;"; fi
    if grep -q 'fake curl:' <<<"${OUT}"; then problems+=" a request the scenario forbids;"; fi
    if [[ -z "${problems}" ]]; then pass "${what}"; else fail "${what}:${problems} output: ${OUT}"; fi
}
says() { if grep -qF -- "$2" <<<"${OUT}"; then pass "$1"; else fail "$1: no '$2' in: ${OUT}"; fi; }
asked() {
    local n
    n="$(grep -c -- "$2" "${WORK}/calls" || true)"
    if [[ "${n}" == "$3" ]]; then pass "$1"; else fail "$1: ${n} calls matching '$2', wanted $3: $(cat "${WORK}/calls")"; fi
}

V=1.2.3
ALL="{\"amd64\":\"${V}\",\"aarch64\":\"${V}\"}"
NONE='{"amd64":"","aarch64":""}'

# --- cases -------------------------------------------------------------------------------
run 1.2.3 false "200 404 - -" "200 404 - -" "200 404 - -"
check "nothing exists (authenticated 404): publish, skip-existing = version everywhere" 0 true "${ALL}" "${V}"
asked "three pull tokens with the job's credentials (on stdin)" "^token .* auth$" 3
asked "three HEADs with them" "^head .* auth$" 3
asked "nothing was asked anonymously" " anon$" 0

run 1.2.3 false "403 - 403 -" "403 - 403 -" "403 - 403 -"
check "nothing exists (both tokens refused): publish, the builder's check decides" 0 true "${ALL}" "${V}"
asked "each package was asked anonymously after the refusal" "^token .* anon$" 3
says "a refused package is reported" "ghcr.io/${M}:${V}: refused"

run 1.2.3 false "200 403 200 403" "200 401 200 403" "200 403 200 401"
check "private and refused (HEAD 401/403 for both tokens), complete false" 0 true "${ALL}" "${V}"

run 1.2.3 true "200 403 200 403" "200 401 200 403" "200 403 200 401"
check "private and refused, complete true: an empty skip-existing for each refused package" 0 true "${NONE}" ""

run 1.2.3 true "200 404 - -" "200 404 - -" "200 404 - -"
check "nothing exists (authenticated 404), complete true: an empty skip-existing everywhere" 0 true "${NONE}" ""

run 1.2.3 false "200 200 - -" "- - - -" "- - - -"
check "the manifest exists: nothing is built" 0 false "{}" "${V}"
says "the notice says it is published" "is published already; nothing is built"
asked "no architecture was asked" "amd64\|aarch64" 0

run 1.2.3 true "200 200 - -" "- - - -" "- - - -"
check "the manifest exists, complete true: nothing is built either" 0 false "{}" "${V}"

run 1.2.3 false "200 404 403 -" "200 404 403 -" "200 404 403 -"
check "private but readable with packages: read (version absent): publish" 0 true "${ALL}" "${V}"
asked "a readable package is not asked anonymously" " anon$" 0

run 1.2.3 false "403 - 200 200" "- - - -" "- - - -"
check "public, the job's token refused, anonymous 200: present, nothing is built" 0 false "{}" "${V}"

run 1.2.3 false "403 - 200 404" "403 - 200 404" "200 403 200 404"
check "anonymous 404 (public package without the version): absent, publish" 0 true "${ALL}" "${V}"

run 1.2.3 false "200 404 - -" "200 200 - -" "200 404 - -"
check "one architecture present, no manifest: fails, publishes nothing" 1 "" "" ""
says "the error names the image that exists" "ghcr.io/${A}:${V} exist(s)"
says "the error names the manifest" "the manifest ghcr.io/${M}:${V} does not"
says "the error names re-running the failed jobs" "Re-run the failed jobs"
says "the error names complete: true" "complete: true"
says "the error names raising the version" "raise the version"

run 1.2.3 true "200 404 - -" "200 200 - -" "200 404 - -"
check "one architecture present, complete true: it keeps the version, the absent ones skip nothing" \
    0 true "{\"amd64\":\"${V}\",\"aarch64\":\"\"}" ""

run 1.2.3 false "200 404 - -" "200 200 - -" "403 - 403 -"
check "one architecture present, the other refused: fails" 1 "" "" ""

run 1.2.3 true "403 - 403 -" "200 200 - -" "403 - 403 -"
check "one architecture present, the rest refused, complete true: only the refused skip nothing" \
    0 true "{\"amd64\":\"${V}\",\"aarch64\":\"\"}" ""

run 1.2.3 false "200 404 - -" "200 200 - -" "403 - 200 200"
check "all architectures present, no manifest: fails" 1 "" "" ""
says "the error names both images" "ghcr.io/${A}:${V} ghcr.io/${B}:${V} exist(s)"

run 1.2.3 true "200 404 - -" "200 200 - -" "200 200 - -"
check "all architectures present, complete true: the manifest is published, the images skipped" 0 true "${ALL}" ""

run 1.2.3 false "200 500 - -" "- - - -" "- - - -"
check "registry 500 on the manifest HEAD: fails" 1 "" "" ""
says "the error names the answer" "registry answered 500"

run 1.2.3 false "200 404 - -" "403 - 200 500" "- - - -"
check "registry 500 on an anonymous HEAD: fails" 1 "" "" ""

run 1.2.3 false "502 - - -" "- - - -" "- - - -"
check "token endpoint 502: fails" 1 "" "" ""
says "the error names the token endpoint's answer" "registry answered 502"

run 1.2.3 false "200 404 - -" "200 404 - -" "000 - - -"
check "no connection: fails" 1 "" "" ""
says "the error names the failed connection" "registry answered 000"

run 1.2.3 true "200 429 - -" "- - - -" "- - - -"
check "registry 429, complete true: fails all the same" 1 "" "" ""

run 1.3.0 false "- - - -" "- - - -" "- - - -"
check "superseded commit (main names another version): nothing, success" 0 false "{}" "${V}"
says "the notice names both versions" "names 1.2.3, main names 1.3.0 now"
asked "the registry was not asked" "." 0

run 1.3.0 true "- - - -" "- - - -" "- - - -"
check "superseded commit, complete true: nothing all the same" 0 false "{}" "${V}"


# --- main-now: the version on main, read again where the pushing happens ----------------
if [[ -s "${WORK}/main-now.sh" ]] && cmp -s "${WORK}/main-now.sh" "${WORK}/main-now-manifest.sh"; then
    pass "the build and the manifest job carry the same main-now step ($(wc -l <"${WORK}/main-now.sh") lines)"
else
    fail "the build and the manifest job carry the same main-now step"
fi
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PRODUCT="${WORK}/github/LinumIQ/ha-demo"
git init -q -b main "${PRODUCT}"
mkdir -p "${PRODUCT}/demo-app"
# main_config <config.yaml content>: a new commit on main of the stand-in product.
main_config() {
    printf '%s' "$1" >"${PRODUCT}/demo-app/config.yaml"
    git -C "${PRODUCT}" add -A
    git -C "${PRODUCT}" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false \
        commit -q --allow-empty -m change
}
# main_now <version being published> [<repository URL>]
main_now() {
    STATUS=0
    OUT="$(env APP=demo-app VERSION="$1" REPOSITORY_URL="${2:-file://${PRODUCT}}" \
        bash --noprofile --norc -eo pipefail "${WORK}/main-now.sh" 2>&1)" || STATUS=$?
}
is() { if [[ "${STATUS}" == "$2" ]]; then pass "$1"; else fail "$1 (exit ${STATUS}, wanted $2): ${OUT}"; fi; }

main_config $'name: Demo\nversion: "1.2.3"\nslug: demo\n'
main_now 1.2.3
is "main names the version (double-quoted): go on" 0
says "it says so" "main still names demo-app 1.2.3."
main_config $'name: Demo\nversion: \'1.2.3\'  # the release\n'
main_now 1.2.3
is "single-quoted, with a comment: go on" 0
main_config $'name: Demo\nversion: 1.2.3\n'
main_now 1.2.3
is "plain: go on" 0
main_config $'name: Demo\nversion: "1.3.0"\n'
main_now 1.2.3
is "main names another version now: stop" 1
says "the error says main names another version now" "main names demo-app 1.3.0 now, this run publishes 1.2.3: nothing is pushed"
main_config $'name: Demo\nversion: "1.2.3"\nversion: "1.3.0"\n'
main_now 1.2.3
is "two version lines: stop" 1
says "the error says it cannot read the version" "has no single plain top-level version: line"
main_config $'name: Demo\nversion: "1.2.\\x33"\n'
main_now 1.2.3
is "an escaped version: stop" 1
main_config $'name: Demo\nversions:\n  version: "1.2.3"\n'
main_now 1.2.3
is "no top-level version: stop" 1
git -C "${PRODUCT}" rm -q demo-app/config.yaml
git -C "${PRODUCT}" -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -q -m gone
main_now 1.2.3
is "no config.yaml on main: stop" 1
says "the error says so" "main has no demo-app/config.yaml"
main_now 1.2.3 "file://${WORK}/github/LinumIQ/missing"
is "the repository cannot be read: stop" 1
says "the error says so" "cannot read main of file://${WORK}/github/LinumIQ/missing anonymously"

printf '\n%d passed, %d failed\n' "${PASSED}" "${FAILED}"
(( FAILED == 0 ))
