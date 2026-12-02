#!/usr/bin/env bash
# dPanel build: runs one dPanel application build on a GitHub Actions runner
# and hands the result to dPanel.
#
#   dpanel-build.sh prepare    claim the build, build it, pack it, upload it
#   dpanel-build.sh report     tell dPanel how the build ended
#   dpanel-build.sh heartbeat  (internal) tell dPanel the build is alive
#
# The packaged action (action.yml) and the "inline" workflow flavour run this
# same file. It needs bash, curl, jq, git, tar, gzip, sha256sum and docker on
# the runner, and nothing else.
#
# It knows no language or framework. It runs exactly the build steps dPanel
# returns for this build (the repository's own definition), in the
# definition's folder, inside a container of the target distribution, at the
# same absolute path and as a user of the same name as on the server.
# Runtimes the definition declares are installed generically with a pinned
# mise, as the server installs them.
#
# Inputs come from the environment (see action.yml):
#   DPANEL_URL, DPANEL_BUILD_ID, DPANEL_BUILD_NONCE, DPANEL_BUILD_COMMIT,
#   DPANEL_WORKFLOW_VERSION, DPANEL_GITHUB_TOKEN (the job's GITHUB_TOKEN:
#   checkout, and the upload of the build to dPanel's draft release).
# Nothing secret is ever put on a command line or printed.
#
# API contract: dPanel backend docs/applications/github-actions-build-api.md.
set -Eeuo pipefail
# Normal file modes for the checkout and the build output (the server keeps
# them); secrets live only in 0700 folders and 0600 files.
umask 022

readonly DPANEL_BUILD_ACTION_VERSION="1.0.0"
readonly OIDC_AUDIENCE="dpanel-build"
readonly MANIFEST_NAME=".dpanel-build.json"
readonly LOG_TAIL_LINES=50
readonly LOG_TAIL_MAX_BYTES=8192
# Build variable values shorter than this are not masked (see mask_secrets).
readonly MASK_MIN_LENGTH=4
# An absolute path of plain characters, with no "." or ".." component.
readonly SAFE_PATH='^(/(?!\.\.?(/|$))[A-Za-z0-9._+@-]+)+$'
readonly DEFAULT_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# The action's own folder inside the build container (build variables file,
# command file). It is never inside the application folder, so it is never
# packed.
readonly CTR_DIR="/.dpanel-build"

STATE="${DPANEL_STATE_DIR:-${RUNNER_TEMP:-/tmp}/dpanel-build}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# ------------------------------------------------------------------ helpers

log() { printf 'dpanel-build: %s\n' "$*"; }

# Escapes text for a workflow command (::error:: and ::add-mask::).
escape_data() {
  local s=$1
  s=${s//'%'/'%25'}
  s=${s//$'\r'/'%0D'}
  s=${s//$'\n'/'%0A'}
  printf '%s' "$s"
}

# One line of printable text from dPanel or the build, safe to print.
one_line() { printf '%s' "$1" | tr -d '\000-\037\177' | cut -c1-300; }

# Stops the current command with a message for the person reading the run.
# The message is kept for the failure report (failure.message).
die() {
  printf '::error::%s\n' "$(escape_data "$*")"
  if [[ -d "$STATE" ]]; then printf '%s' "$*" >"$STATE/last_error" 2>/dev/null || true; fi
  exit 1
}

set_output() {
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# x86_64 -> amd64, aarch64 -> arm64 (same map as iac-modules dpanel-runtime).
normalize_arch() {
  case "$1" in
    x86_64 | amd64) printf amd64 ;;
    aarch64 | arm64) printf arm64 ;;
    *) printf '%s' "$1" ;;
  esac
}

# The state folder: non-secret progress files at the top, secrets in
# private/ (deleted as soon as the build is packed).
init_state() {
  mkdir -p "$STATE" "$STATE/private" "$STATE/tmp"
  chmod 700 "$STATE" "$STATE/private" "$STATE/tmp"
}

# Where the build is now, for the failure report: a label and the step index
# (-1 outside the steps).
set_where() {
  printf '%s\n' "$1" >"$STATE/where"
  printf '%s\n' "${2:--1}" >"$STATE/where_index"
}

require_tools() {
  local tool missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || die "This runner is missing: ${missing[*]}. Install them, or use a GitHub-hosted runner."
}

validate_inputs() {
  [[ "${DPANEL_BUILD_ID:-}" =~ ^rb_[a-z0-9]{20}$ ]] ||
    die "The build input is missing or not a dPanel build ID. dPanel starts this workflow; don't run it by hand."
  [[ "${DPANEL_BUILD_NONCE:-}" =~ ^[0-9a-f]{64}$ ]] ||
    die "The nonce input is missing or not valid. dPanel starts this workflow; don't run it by hand."
  [[ "${DPANEL_BUILD_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] ||
    die "The commit input must be a full 40-character commit SHA."
  [[ "${DPANEL_WORKFLOW_VERSION:-1}" =~ ^[0-9]{1,6}$ ]] ||
    die "The workflow-version input must be a number."
  check_dpanel_url "${DPANEL_URL:-}"
}

# The OIDC token goes only to HTTPS (plain HTTP only to this machine, for
# the action's own tests).
check_dpanel_url() {
  local url=$1
  [[ "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] && return 0
  [[ "$url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] && return 0
  die "The dpanel-url input must be an https:// address."
}

# ------------------------------------------------------- dPanel API client
# Everything that knows the shape of dPanel's runner API is in this section:
# the three calls (claim, events, result) and the mapping of the claim
# answer to the build spec the rest of the script uses (normalize_claim).

# A fresh GitHub OIDC token for dPanel (they live about 5 minutes, so every
# call asks for its own). Written only to this function's stdout.
oidc_token() {
  [[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" && -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]] || {
    printf '::error::%s\n' "Add 'permissions: id-token: write' to the workflow, so the build can sign in to dPanel." >&2
    return 1
  }
  local hdr body sep="?" ok=0
  [[ "$ACTIONS_ID_TOKEN_REQUEST_URL" == *\?* ]] && sep="&"
  hdr=$(mktemp "$STATE/tmp/oidc-hdr.XXXXXX")
  body=$(mktemp "$STATE/tmp/oidc-body.XXXXXX")
  printf 'Authorization: Bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" >"$hdr"
  if curl -sS --fail --max-time 30 -H @"$hdr" -o "$body" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}${sep}audience=${OIDC_AUDIENCE}" 2>/dev/null; then
    jq -er '.value | select(type == "string" and length > 0)' "$body" && ok=1
  fi
  rm -f "$hdr" "$body"
  ((ok == 1))
}

# api_post <path> <body file> <answer file>: prints the HTTP status (000 when
# dPanel could not be reached). Retries network errors and 5xx with backoff
# (a claim that answered 503 bound nothing, so it is sent again too) and 429
# (per repository or per client address) after its Retry-After, for up to
# about two minutes.
api_post() {
  local path=$1 body=$2 out=$3 token hdr headers code=000 waited=0 delay
  headers=$(mktemp "$STATE/tmp/api-headers.XXXXXX")
  while :; do
    if token=$(oidc_token); then
      # Never printed, but masked like every token the action holds
      # (stdout here carries the HTTP status, so stderr).
      printf '::add-mask::%s\n' "$(escape_data "$token")" >&2
      hdr=$(mktemp "$STATE/tmp/api-hdr.XXXXXX")
      printf 'Authorization: Bearer %s\nContent-Type: application/json\nAccept: application/json\nUser-Agent: dpanel-build-action/%s\n' \
        "$token" "$DPANEL_BUILD_ACTION_VERSION" >"$hdr"
      token=""
      code=$(curl -sS -o "$out" -D "$headers" -w '%{http_code}' --max-time 30 -X POST -H @"$hdr" \
        --data-binary @"$body" "${DPANEL_URL%/}${path}" 2>/dev/null) || code=000
      rm -f "$hdr"
    else
      code=000
    fi
    case "$code" in
      000 | 5??) delay=$((waited < 10 ? 5 : 15)) ;;
      429)
        delay=$(tr -d '\r' <"$headers" | awk -F': *' 'tolower($1) == "retry-after" && $2 ~ /^[0-9]+$/ {print $2; exit}')
        delay=${delay:-10}
        ((delay > 60)) && delay=60
        ((delay < 1)) && delay=1
        ;;
      *) break ;;
    esac
    ((waited + delay > ${DPANEL_RETRY_SECONDS:-120})) && break
    sleep "$delay"
    waited=$((waited + delay))
  done
  rm -f "$headers"
  printf '%s' "$code"
}

# dPanel's error sentence and reason from an error answer, safe to print.
api_error() {
  local msg reason
  msg=$(jq -r '(.error // .message // empty) | strings' "$1" 2>/dev/null || true)
  reason=$(api_reason "$1")
  msg=$(one_line "${msg:-no message}")
  [[ -n "$reason" ]] && msg="$msg ($(one_line "$reason"))"
  printf '%s' "$msg"
}

api_reason() { jq -r '(.reason // empty) | strings' "$1" 2>/dev/null || true; }

# client_claim <spec file>: claims the build and writes the normalized spec.
client_claim() {
  local spec=$1 body answer code
  body="$STATE/tmp/claim-request.json"
  answer="$STATE/private/claim-answer.json"
  jq -n \
    --arg build_id "$DPANEL_BUILD_ID" \
    --arg nonce "$DPANEL_BUILD_NONCE" \
    --argjson workflow_version "${DPANEL_WORKFLOW_VERSION:-1}" \
    --arg action_version "$DPANEL_BUILD_ACTION_VERSION" \
    --arg os "$(uname -s)" \
    --arg arch "$(uname -m)" \
    '{build_id: $build_id, nonce: $nonce, workflow_version: $workflow_version,
      action_version: $action_version, runner: {os: $os, arch: $arch}}' >"$body"
  code=$(api_post "/api/v2/builds/claim" "$body" "$answer")
  case "$code" in
    2??) ;;
    000) die "dPanel could not be reached at ${DPANEL_URL%/} to claim the build." ;;
    *) die "dPanel refused the build (HTTP $code): $(api_error "$answer")" ;;
  esac
  normalize_claim "$answer" >"$spec" || die "dPanel's answer to the claim is not a build this action understands."
  rm -f "$answer"
}

# Maps dPanel's claim answer (contract §1.3) to the build spec. Every key is
# always present:
# {build_id, application_id, commit, strategy, image,
#  target: {os, arch, arch_uname, libc, libc_version, distro, distro_version, key},
#  path, user, home, workdir, steps: [{name, commands: [...]}],
#  variables: [{key, value, mask}],
#  runtimes: [{name, version, tool, plugin: null|{url, ref}, os_packages: {manager, packages}, settings,
#              path, install_path}],
#  mise: null|{version, sha256: {amd64, arm64}, env, installs_dir, runtime_root},
#  output: {provider, container_id, container_name, name, upload_url, content_type, max_bytes},
#  manifest,
#  report_log_tail, heartbeat_seconds, deadline}
normalize_claim() {
  jq -e '
    def str: if . == null then "" else tostring end;
    def cmds: if . == null then [] elif type == "array" then map(tostring) else [tostring] end;
    (.data // {}) as $a
    | ($a.target // {}) as $t
    | {
        build_id: ($a.build_id | str),
        application_id: ($a.application_id | str),
        commit: ($a.commit | str | ascii_downcase),
        strategy: ($a.strategy // "native"),
        image: ($a.image | str),
        target: {
          os: ($t.os | str), arch: ($t.arch | str), arch_uname: ($t.arch_uname | str),
          libc: ($t.libc | str), libc_version: ($t.libc_version | str),
          distro: ($t.distro | str), distro_version: ($t.distro_version | str), key: ($t.key | str)
        },
        path: ($a.path | str),
        user: ($a.user | str),
        home: ($a.home | str),
        workdir: ($a.workdir | str),
        steps: [($a.steps // [])[] | {name: (.name | str), commands: ((.commands // .cmd // .command) | cmds)}],
        # mask: false only when dPanel says exactly false; a missing or
        # unexpected flag masks the value (fail safe).
        variables: [($a.variables // [])[] | {key: (.key | str), value: (.value | str),
                                              mask: (.mask != false)}],
        runtimes: [($a.runtimes // [])[] | {
          name: (.name | str), version: (.version | str), tool: (if has("tool") then (.tool | str) else (.name | str) end),
          plugin: (if (.plugin | type) == "object" then {url: (.plugin.url | str), ref: (.plugin.ref | str)} else null end),
          os_packages: {manager: (.os_packages.manager // "apt" | str), packages: (.os_packages.packages // [] | map(tostring))},
          path: (.path | str), install_path: (.install_path | str),
          settings: (.settings // {})
        }],
        mise: (if ($a.mise | type) == "object"
               then {version: ($a.mise.version | str), sha256: ($a.mise.sha256 // {}), env: ($a.mise.env // {}),
                     installs_dir: ($a.mise.installs_dir // "/usr/local/share/mise/installs" | str),
                     runtime_root: ($a.mise.runtime_root // "/opt/dpanel/runtimes" | str)}
               else null end),
        output: {
          provider: ($a.output.provider | str), container_id: ($a.output.container_id | str),
          container_name: ($a.output.container_name | str), name: ($a.output.name | str),
          upload_url: ($a.output.upload_url | str), content_type: ($a.output.content_type // "application/gzip" | str),
          max_bytes: ($a.output.max_bytes // 1073741824)
        },
        manifest: $a.manifest,
        report_log_tail: (if $a.report_log_tail == false then false else true end),
        heartbeat_seconds: ($a.heartbeat_seconds // 30),
        deadline: ($a.deadline | str)
      }' "$1"
}

# client_event <json body>: one event (contract §1.4). Never fails the
# build. Prints "cancel" when dPanel has stopped the build.
client_event() {
  local body answer code
  body=$(mktemp "$STATE/tmp/event.XXXXXX")
  answer=$(mktemp "$STATE/tmp/event-answer.XXXXXX")
  printf '%s' "$1" >"$body"
  code=$(api_post "/api/v2/builds/${DPANEL_BUILD_ID}/events" "$body" "$answer")
  if [[ "$code" == 409 && "$(api_reason "$answer")" == build_not_active ]] ||
    { [[ "$code" == 2?? ]] && jq -e '.data.cancel == true' "$answer" >/dev/null 2>&1; }; then
    printf 'cancel'
  fi
  rm -f "$body" "$answer"
}

event_heartbeat() { client_event '{"type":"heartbeat"}'; }

event_phase() { client_event "$(jq -cn --arg phase "$1" '{type: "phase", phase: $phase}')"; }

# event_step <index> <name> <started|succeeded|failed>
event_step() {
  client_event "$(jq -cn --argjson index "$1" --arg name "$2" --arg status "$3" --arg at "$(now_utc)" \
    '{type: "step", step_index: $index, step_name: $name[:128], status: $status, at: $at}')"
}

# dPanel stopped this build (409 build_not_active: cancelled, timed out, or
# superseded by a newer deploy): stop at once, cleanly, and upload nothing.
# The job does not fail; the action's upload step is skipped (output
# stopped=true) and "report" sends nothing.
stop_cleanly() {
  : >"$STATE/cancelled"
  set_output stopped true
  printf '::notice::%s\n' "dPanel stopped this build (cancelled, timed out or replaced by a newer deploy). Nothing is uploaded."
  exit 0
}

# send_event <event function> [args]: a cancel answer stops the build here.
send_event() {
  if [[ "$("$@" || true)" == cancel ]]; then
    stop_cleanly
  fi
}

# client_result <result body file>: prints the HTTP status (contract §1.5),
# or "stopped" when dPanel answers 409 build_not_active.
client_result() {
  local answer code
  answer=$(mktemp "$STATE/tmp/result-answer.XXXXXX")
  code=$(api_post "/api/v2/builds/${DPANEL_BUILD_ID}/result" "$1" "$answer")
  if [[ "$code" == 409 && "$(api_reason "$answer")" == build_not_active ]]; then
    code=stopped
  elif [[ "$code" != 2?? ]]; then
    printf '::error::%s\n' "$(escape_data "dPanel did not accept the build result (HTTP $code): $(api_error "$answer")")" >&2
  fi
  rm -f "$answer"
  printf '%s' "$code"
}

# ----------------------------------------------------------------- spec

spec() { jq -r "$1" "$STATE/spec.json"; }

# Refuses a spec the rest of the script cannot run safely.
validate_spec() {
  local s="$STATE/spec.json" path user workdir home
  [[ "$(spec .build_id)" == "$DPANEL_BUILD_ID" ]] || die "dPanel answered for another build."
  [[ "$(spec .commit)" == "$DPANEL_BUILD_COMMIT" ]] || die "The commit input does not match the commit dPanel asked to build."
  jq -e '.application_id | test("^[A-Za-z0-9_.:-]{1,128}$")' "$s" >/dev/null || die "dPanel's build has no application ID."
  jq -e '.image | test("^[A-Za-z0-9][A-Za-z0-9._/:@+-]{0,254}$")' "$s" >/dev/null ||
    die "dPanel's build has no valid container image."
  jq -e '.target | (.os | length > 0) and (.arch | length > 0) and (.arch != "unknown")' "$s" >/dev/null ||
    die "dPanel's build has no target architecture."
  jq -e '.strategy == "native" or .strategy == "cross"' "$s" >/dev/null || die "dPanel's build strategy must be native or cross."
  path=$(spec .path)
  [[ "$path" =~ ^/[A-Za-z0-9._@+-]+(/[A-Za-z0-9._@+-]+)+$ && "/$path/" != *"/../"* && "/$path/" != *"/./"* ]] ||
    die "dPanel's build path must be an absolute folder path."
  case "$path" in
    /proc/* | /sys/* | /dev/* | /etc/* | /usr/* | /bin/* | /sbin/* | /lib*/* | /run/* | "$CTR_DIR"*)
      die "dPanel's build path is a system folder."
      ;;
  esac
  user=$(spec .user)
  [[ "$user" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$user" != root ]] || die "dPanel's build user name is not valid."
  home=$(spec .home)
  [[ -z "$home" || "$home" =~ ^/[A-Za-z0-9._@+-]+(/[A-Za-z0-9._@+-]+)*$ ]] || die "dPanel's build home folder is not valid."
  workdir=$(spec .workdir)
  [[ -z "$workdir" || ("$workdir" != /* && "/$workdir/" != *"/../"*) ]] ||
    die "The definition's workdir must be a folder inside the application."
  jq -e '.variables | all(.[]; .key | test("^[A-Za-z_][A-Za-z0-9_]*$"))' "$s" >/dev/null ||
    die "A build variable has a name that is not valid."
  validate_runtimes
  validate_output
  # The manifest is written verbatim; it must name this build.
  jq -e '(.manifest | type == "object")
         and ((.manifest.build_id | tostring) == .build_id)
         and ((.manifest.application_id | tostring) == .application_id)
         and ((.manifest.commit | tostring | ascii_downcase) == .commit)
         and (.manifest.target | type == "object")' "$s" >/dev/null ||
    die "dPanel's manifest does not name this build, application and commit."
}

# The only place the build goes: one asset of the draft release dPanel made
# for this build, in this repository (contract §1.3 "output", §3.1). The
# upload URL must name exactly that release and asset, on GitHub's upload
# host (plain HTTP only on this machine, for the action's own tests).
validate_output() {
  local s="$STATE/spec.json" url prefix repo rest
  [[ "$(spec .output.provider)" == github_release ]] ||
    die "dPanel's build asks for the output provider \"$(spec .output.provider)\", which this action does not know. Update the action, or build on the server."
  jq -e '.output | (.container_id | test("^[0-9]{1,20}$")) and (.container_name | test("^dpanel-build-[A-Za-z0-9._-]{1,120}$"))
                   and (.name | test("^[A-Za-z0-9._-]{1,200}\\.tar\\.gz$"))
                   and (.content_type | test("^[a-z0-9.+-]+/[a-z0-9.+-]+$"))
                   and (.max_bytes | type == "number" and . > 0)' "$s" >/dev/null ||
    die "dPanel's output (draft release, asset name, type or size limit) is not valid."
  url=$(spec .output.upload_url)
  repo="${GITHUB_REPOSITORY:-}"
  case "${GITHUB_SERVER_URL:-https://github.com}" in
    https://github.com) prefix="https://uploads.github.com" ;;
    https://*) prefix="${GITHUB_SERVER_URL%/}/api/uploads" ;;
    *) prefix="" ;;
  esac
  # The path and query must be exactly this repository's release and asset.
  rest="/repos/$repo/releases/$(spec .output.container_id)/assets?name=$(spec .output.name)"
  if [[ -n "$prefix" && "${url,,}" == "${prefix,,}${rest,,}" ]]; then
    return 0
  fi
  if [[ "$url" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/.*)$ && "${BASH_REMATCH[3],,}" == "${rest,,}" ]]; then
    return 0
  fi
  die "dPanel's upload URL is not the draft release $(spec .output.container_name) of ${repo}; nothing is uploaded."
}

# Refuses runtimes the action cannot install exactly like the server.
validate_runtimes() {
  local s="$STATE/spec.json" unknown
  jq -e '.runtimes | all(.[];
      (.name | test("^[a-z0-9][a-z0-9._-]*$"))
      and (.version | test("^[A-Za-z0-9][A-Za-z0-9._+-]*$"))
      and (.tool == "" or (.tool | test("^[A-Za-z0-9][A-Za-z0-9._/:-]*$")))
      and (.plugin == null or ((.plugin.url | test("^https://[A-Za-z0-9._/~:-]+$")) and (.plugin.ref | test("^[A-Za-z0-9._/-]+$"))))
      and (.os_packages.manager == "apt" or (.os_packages.packages | length) == 0)
      and (.os_packages.packages | all(.[]; test("^[a-z0-9][a-z0-9.+-]*$"))))' "$s" >/dev/null ||
    die "A runtime in dPanel's build is not valid."
  unknown=$(jq -r --argjson known "$KNOWN_RUNTIME_SETTINGS" \
    '[.runtimes[] | .name as $n | (.settings | keys[]) | select(. as $k | $known | index($k) | not) | "\($n).\(.)"] | join(", ")' "$s")
  [[ -z "$unknown" ]] ||
    die "dPanel's build asks for runtime settings this action does not know ($unknown). Update the action, or build on the server."
  jq -e '.runtimes | all(.[]; .settings as $x
      | (($x.global_packages // []) | type == "array" and all(.[]; type == "string" and test("^[@A-Za-z0-9][A-Za-z0-9@._/^~=<>-]*$")))
      and (($x.profile // "") | type == "string" and test("^[a-z0-9_-]*$"))
      and (($x.components // []) | type == "array" and all(.[]; type == "string" and test("^[a-z0-9_-]+$")))
      and (($x.home // "") | type == "string" and (. == "" or test("^/[A-Za-z0-9._/-]+$"))))' "$s" >/dev/null ||
    die "A runtime setting in dPanel's build is not valid."
  if jq -e '[.runtimes[] | select(.tool != "")] | length > 0' "$s" >/dev/null; then
    jq -e '.mise != null and (.mise.version | test("^[0-9][0-9A-Za-z.+-]*$"))
           and (.mise.env | type == "object" and all(keys[]; test("^[A-Za-z_][A-Za-z0-9_]*$")))' "$s" >/dev/null ||
      die "dPanel's build declares runtimes but no valid mise (version, checksums, environment)."
    # Runtime path rule (contract §1.3): every runtime at exactly the
    # server's absolute paths, under mise's installs folder and dPanel's
    # runtime root.
    jq -e --arg safe "$SAFE_PATH" '
      def under($root): startswith($root + "/");
      (.mise.installs_dir | test($safe) and endswith("/installs")) and (.mise.runtime_root | test($safe))
      and (.mise.installs_dir as $installs | .mise.runtime_root as $root
           | all(.runtimes[] | select(.tool != "");
                 (.path | test($safe) and under($root)) and (.install_path | test($safe) and under($installs))))' "$s" >/dev/null ||
      die "dPanel's build has no valid runtime paths (path, install_path, installs_dir, runtime_root)."
  fi
  jq -e --arg safe "$SAFE_PATH" '.runtimes | all(.[]; (.path == "" or (.path | test($safe))) and (.install_path == "" or (.install_path | test($safe))))' "$s" >/dev/null ||
    die "dPanel's build has a runtime path that is not valid."
}

# Registers with ::add-mask:: (each line of a multi-line value), before
# anything runs, every build variable dPanel marks "mask": true or does not
# mark at all; only the ones it marks false (its public platform facts,
# DPANEL_TARGET_* and DPANEL_BUILD_*) stay readable (contract §1.3). The
# tokens the action holds are masked too (DPANEL_SYSTEM_GIT_TOKEN here, each
# OIDC token in api_post). Values shorter than
# MASK_MIN_LENGTH characters are left out: masking "0" or "yes" would blank
# out those strings everywhere in the job's log, and a value that short
# protects nothing. Keeps the masked values for the failed-step log tail.
mask_secrets() {
  local filter='.variables[] | select(.mask) | .value'
  jq -r --argjson min "$MASK_MIN_LENGTH" "$filter"' | split("\n")[] | sub("\r$"; "") | select(length >= $min)' \
    "$STATE/spec.json" |
    while IFS= read -r line; do
      printf '::add-mask::%s\n' "$(escape_data "$line")"
    done
  jq --argjson min "$MASK_MIN_LENGTH" \
    "[$filter | select(length >= \$min)] + [env.DPANEL_GITHUB_TOKEN // \"\" | select(length > 0)] | sort_by(-length)" \
    "$STATE/spec.json" >"$STATE/private/secrets.json"
  if [[ -n "${DPANEL_GITHUB_TOKEN:-}" ]]; then
    printf '::add-mask::%s\n' "$(escape_data "$DPANEL_GITHUB_TOKEN")"
  fi
}

# -------------------------------------------------------------- heartbeat

start_heartbeat() {
  local seconds
  seconds=$(spec '.heartbeat_seconds | if type == "number" then . else 30 end | floor
                  | if . < 5 then 5 elif . > 60 then 60 else . end')
  printf '%s\n' "$seconds" >"$STATE/heartbeat_seconds"
  rm -f "$STATE/heartbeat.stop"
  if command -v setsid >/dev/null 2>&1; then
    setsid bash "$SELF" heartbeat </dev/null >/dev/null 2>&1 &
  else
    nohup bash "$SELF" heartbeat </dev/null >/dev/null 2>&1 &
  fi
  printf '%s\n' "$!" >"$STATE/heartbeat.pid"
}

stop_heartbeat() {
  local pid
  : >"$STATE/heartbeat.stop" 2>/dev/null || true
  pid=$(cat "$STATE/heartbeat.pid" 2>/dev/null || true)
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; fi
  rm -f "$STATE/heartbeat.pid"
}

# Runs in the background until "report" stops it (at most 6 hours). When
# dPanel answers that the build was stopped, it removes the build container,
# which ends the running command.
cmd_heartbeat() {
  local interval started
  interval=$(cat "$STATE/heartbeat_seconds" 2>/dev/null || echo 30)
  started=$(date +%s)
  trap 'exit 0' TERM INT
  while [[ -d "$STATE" && ! -e "$STATE/heartbeat.stop" ]]; do
    if [[ "$(event_heartbeat || true)" == cancel && ! -e "$STATE/cancelled" ]]; then
      : >"$STATE/cancelled"
      if [[ -s "$STATE/container" ]]; then docker rm -f "$(cat "$STATE/container")" >/dev/null 2>&1 || true; fi
    fi
    (($(date +%s) - started > 21600)) && break
    sleep "$interval" &
    wait $! || true
  done
}

# -------------------------------------------------------------- checkout

checkout() {
  local src="$STATE/src" commit server auth head
  commit=$(spec .commit)
  server="${GITHUB_SERVER_URL:-https://github.com}"
  [[ -n "${GITHUB_REPOSITORY:-}" ]] || die "GITHUB_REPOSITORY is not set; run this on GitHub Actions."
  rm -rf "$src"
  mkdir -p "$src"
  git -C "$src" init -q
  git -C "$src" remote add origin "${server%/}/${GITHUB_REPOSITORY}.git"
  if [[ -n "${DPANEL_GITHUB_TOKEN:-}" ]]; then
    auth=$(printf 'x-access-token:%s' "$DPANEL_GITHUB_TOKEN" | base64 | tr -d '\n')
    printf '::add-mask::%s\n' "$auth"
    # The token reaches git through its environment, never its command line.
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.${server%/}/.extraheader" GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $auth" \
      git -C "$src" fetch -q --no-tags --depth 1 origin "$commit" || die "Could not fetch commit $commit of ${GITHUB_REPOSITORY}."
    auth=""
  else
    git -C "$src" fetch -q --no-tags --depth 1 origin "$commit" || die "Could not fetch commit $commit of ${GITHUB_REPOSITORY}."
  fi
  git -C "$src" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
  head=$(git -C "$src" rev-parse HEAD)
  [[ "$head" == "$commit" ]] || die "The checkout is at $head, not at $commit."
  printf '%s\n' "$head" >"$STATE/head"
  log "checked out ${GITHUB_REPOSITORY} at $commit"
}

# ------------------------------------------------------------- container

container() { cat "$STATE/container"; }

# cexec <workdir> <command...>: as the build user, with the build environment.
cexec() {
  local dir=$1
  shift
  docker exec -u "$BUILD_UID:$BUILD_GID" -w "$dir" \
    -e "HOME=$BUILD_HOME" -e "USER=$BUILD_USER" -e "LOGNAME=$BUILD_USER" \
    -e "PATH=$BUILD_PATH" -e "XDG_CACHE_HOME=$BUILD_HOME/.cache" \
    "$(container)" "$@"
}

croot() { docker exec -u 0 -w / -e "PATH=$DEFAULT_PATH" "$(container)" "$@"; }

# A target fact dPanel does not know is "unknown" (or empty): not checked.
known() { [[ -n "$1" && "$1" != unknown ]]; }

# Starts the container of the target distribution with the checkout at the
# server's absolute path, and checks it is the target.
start_container() {
  local image platform name ctr="$STATE/ctr" facts
  image=$(spec .image)
  platform="linux/$CONTAINER_ARCH"
  name="dpanel-build-${DPANEL_BUILD_ID}-$$"
  rm -rf "$ctr"
  mkdir -p "$ctr"
  chmod 711 "$ctr"
  log "starting $image ($platform)"
  # Registries answer 429/5xx now and then: three tries before giving up.
  local attempt
  for attempt in 1 2 3; do
    docker pull -q --platform "$platform" "$image" >/dev/null && break
    ((attempt < 3)) || die "Could not pull the build image $image for $platform."
    sleep $((attempt * 10))
  done
  docker run -d --name "$name" --platform "$platform" --entrypoint sleep \
    -v "$STATE/src:$(spec .path)" -v "$ctr:$CTR_DIR" \
    "$image" infinity >/dev/null || die "Could not start the build container ($image)."
  printf '%s\n' "$name" >"$STATE/container"

  # shellcheck disable=SC2016 # expanded by the container's shell
  facts=$(croot sh -c '
    . /etc/os-release 2>/dev/null || true
    libc=glibc; libc_version=""
    if ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then libc=musl
    else libc_version=$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n "s/^glibc //p"); fi
    printf "%s\n%s\n%s\n%s\n%s\n" "$(uname -m)" "${ID:-}" "${VERSION_ID:-}" "$libc" "$libc_version"') ||
    die "Could not read the build container's platform."
  local c_arch c_distro c_version c_libc c_libc_version t_distro t_version t_libc
  {
    read -r c_arch
    read -r c_distro
    read -r c_version
    read -r c_libc
    read -r c_libc_version
  } <<<"$facts"
  t_distro=$(spec .target.distro)
  t_version=$(spec .target.distro_version)
  t_libc=$(spec .target.libc)
  [[ "$(normalize_arch "$c_arch")" == "$CONTAINER_ARCH" ]] ||
    die "The build container runs on $c_arch, not on $CONTAINER_ARCH."
  if { known "$t_distro" && [[ "$c_distro" != "$t_distro" ]]; } || { known "$t_version" && [[ "$c_version" != "$t_version" ]]; }; then
    die "The build image $image is $c_distro $c_version, but the target is $t_distro $t_version."
  fi
  if known "$t_libc" && [[ "$c_libc" != "$t_libc" ]]; then
    die "The build image uses $c_libc, but the target uses $t_libc."
  fi
  log "container: $c_distro $c_version, $c_arch, $c_libc $c_libc_version"
}

# Base tools, the build user (same name and home as on the server, same uid
# as the runner so the checkout stays writable) and its folders.
setup_container() {
  local uid gid
  uid=$(id -u)
  gid=$(id -g)
  if [[ "$uid" == 0 ]]; then
    # A runner running as root: build as an ordinary user anyway.
    uid=1000
    gid=1000
  fi
  BUILD_UID=$uid
  BUILD_GID=$gid
  # shellcheck disable=SC2016 # expanded by the container's shell
  croot env DP_USER="$BUILD_USER" DP_UID="$uid" DP_GID="$gid" DP_HOME="$BUILD_HOME" DP_PATH="$(spec .path)" \
    DP_PACKAGES="$(spec '[.runtimes[].os_packages.packages[]] | unique | join(" ")')" sh -eu -c '
    if command -v apt-get >/dev/null 2>&1; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq >/dev/null
      # The OS packages of the runtimes (from dPanel), with the base tools.
      apt-get install -y -qq --no-install-recommends ca-certificates curl git xz-utils unzip libatomic1 $DP_PACKAGES >/dev/null
    elif [ -n "$DP_PACKAGES" ]; then
      echo "The runtimes need apt packages, but the build image has no apt-get." >&2; exit 1
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q ca-certificates curl git xz unzip shadow-utils >/dev/null
    elif command -v apk >/dev/null 2>&1; then
      apk add -q ca-certificates curl git xz unzip shadow >/dev/null
    fi
    # In this throwaway container, another user holding the uid (such as
    # "ubuntu" in ubuntu images) would hide the name of the build user.
    other=$(getent passwd "$DP_UID" | cut -d: -f1 || true)
    if [ -n "$other" ] && [ "$other" != "$DP_USER" ]; then
      userdel "$other" >/dev/null 2>&1 || true
    fi
    if ! getent group "$DP_GID" >/dev/null 2>&1; then
      groupadd -o -g "$DP_GID" dpanelbuild
    fi
    if id -u "$DP_USER" >/dev/null 2>&1; then
      usermod -o -u "$DP_UID" -g "$DP_GID" -d "$DP_HOME" "$DP_USER"
    else
      useradd -o -M -u "$DP_UID" -g "$DP_GID" -d "$DP_HOME" -s /bin/sh "$DP_USER"
    fi
    mkdir -p "$DP_HOME/.cache"
    chown "$DP_UID:$DP_GID" "$DP_HOME" "$DP_HOME/.cache"
    # Folders between the home and the application folder belong to the
    # user, as on the server.
    dir=$(dirname "$DP_PATH")
    while [ "$dir" != "$DP_HOME" ] && [ "${dir#"$DP_HOME"/}" != "$dir" ]; do
      chown "$DP_UID:$DP_GID" "$dir"
      dir=$(dirname "$dir")
    done
  ' || die "Could not prepare the build container (base tools, the runtimes' OS packages and the build user)."
  if [[ "$uid" != "$(id -u)" ]]; then
    croot chown -R "$uid:$gid" "$(spec .path)"
  fi
}

# Settings of a runtime (the runtime installer's runtime_<name>_<key>
# variables, keyed by <key>) that this action applies, each with the meaning
# iac-modules dpanel-runtime gives it. Any other key fails the build: the
# server would install something this action cannot reproduce.
#   global_packages      installed with `npm install --global` into the runtime
#   profile, components  the tool's install options: mise <tool>[profile=...,components=...]
#   home                 the tool's shared store: mise settings <tool>.rustup_home and
#                        <tool>.cargo_home under it, and the runtime's bin folder is
#                        the toolchain's own (<home>/rustup/toolchains/<version>-<triple>/bin)
readonly KNOWN_RUNTIME_SETTINGS='["global_packages", "profile", "components", "home"]'

# Declared runtimes, installed exactly as dPanel says the server's runtime
# installer does, at exactly the server's absolute paths (runtime path rule):
# OS packages, mise at dPanel's version and checksum with dPanel's
# environment, the mise plugin when there is one, system installs into
# install_path, then path/bin first on PATH. Output that links into a runtime
# (a virtualenv's interpreter, for example) then points at the same place on
# the server. A runtime whose tool is "" is not installed with mise (the
# image or the build provides it).
install_runtimes() {
  BUILD_PATH=$DEFAULT_PATH
  (($(spec '[.runtimes[] | select(.tool != "")] | length') > 0)) || {
    spec '.runtimes[] | select(.tool == "") | "dpanel-build: runtime \(.name) is not installed with mise; the image or the build provides it"'
    return 0
  }
  local ctr="$STATE/ctr" label version sha
  case "$CONTAINER_ARCH" in
    arm64) label=arm64 ;;
    amd64) label=x64 ;;
    *) die "Runtimes can be installed on amd64 and arm64 only (this build runs on $CONTAINER_ARCH)." ;;
  esac
  version=$(spec .mise.version)
  sha=$(spec ".mise.sha256.$CONTAINER_ARCH // \"\"")
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "dPanel's build has no mise checksum for $CONTAINER_ARCH."
  {
    cat <<'EOT'
# Written by the dPanel build action, like the server's /etc/mise/config.toml:
# prebuilt runtimes only, system installs only.
[settings]
experimental = true
all_compile = false
node.compile = false
python.compile = false
ruby.compile = false
auto_install = false
exec_auto_install = false
not_found_auto_install = false
EOT
    jq -r '.runtimes[] | select(.tool != "" and (.settings.home // "") != "")
      | "\n[settings.\(.tool)]\nrustup_home = \(.settings.home + "/rustup" | tojson)\ncargo_home = \(.settings.home + "/cargo" | tojson)"' \
      "$STATE/spec.json"
  } >"$ctr/mise-config.toml"
  {
    printf 'set -eu\n'
    jq -r '.mise.env // {} | to_entries[] | select(.key != "PATH") | "export \(.key)=\(.value | tostring | @sh)"' "$STATE/spec.json"
    # mise's system installs land in <system data dir>/installs: the server's
    # installs_dir, so the tools sit at the server's absolute paths.
    jq -r '"export MISE_SYSTEM_DATA_DIR=\(.mise.installs_dir | rtrimstr("/installs") | @sh)"' "$STATE/spec.json"
    cat <<EOT
export PATH='$DEFAULT_PATH'
triple="\$(uname -m)-unknown-linux-gnu"
curl -fsSL --retry 3 -o /usr/local/bin/mise.download 'https://github.com/jdx/mise/releases/download/v$version/mise-v$version-linux-$label'
echo '$sha  /usr/local/bin/mise.download' | sha256sum -c - >/dev/null || { echo 'The mise download does not match the checksum dPanel sent.' >&2; exit 1; }
chmod 755 /usr/local/bin/mise.download && mv /usr/local/bin/mise.download /usr/local/bin/mise
mkdir -p /etc/mise '$(spec .mise.runtime_root)'
cp '$CTR_DIR/mise-config.toml' /etc/mise/config.toml && chmod 644 /etc/mise/config.toml
# dpanel_link <bin folders, one per line> <runtime folder>: <runtime folder>/bin.
dpanel_link() {
  [ -n "\$1" ] || { echo "no bin folder for \$2" >&2; exit 1; }
  mkdir -p "\$2"
  rm -rf "\$2/bin"
  if [ "\$(printf '%s\n' "\$1" | wc -l)" -eq 1 ]; then
    [ -d "\$1" ] || { echo "the bin folder \$1 does not exist" >&2; exit 1; }
    ln -sfn "\$1" "\$2/bin"
  else
    mkdir -p "\$2/bin"
    printf '%s\n' "\$1" | while IFS= read -r dir; do
      for file in "\$dir"/*; do
        if [ -x "\$file" ] && [ ! -d "\$file" ]; then ln -sfn "\$file" "\$2/bin/\$(basename "\$file")"; fi
      done
    done
  fi
}
EOT
    jq -r '.runtimes[]
      | .path as $dir
      | if .tool == "" then
          "echo \("runtime " + .name + " is not installed with mise; the image or the build provides it" | @sh)"
        else
          (.tool + "@" + .version) as $tool
          | ([(.settings.profile // empty | "profile=" + .),
              (.settings.components // empty | "components=" + join(","))]) as $options
          | (.tool + (if ($options | length) > 0 then "[" + ($options | join(",")) + "]" else "" end) + "@" + .version) as $install
          | "echo \("installing " + $install | @sh)",
            (if .plugin != null then "mise plugin install --force \(.tool | @sh) \((.plugin.url + "#" + .plugin.ref) | @sh)" else empty end),
            "(cd / && mise install --system \(if (.settings.home // "") != "" then "--force " else "" end)\($install | @sh))",
            "[ -e \(.install_path | @sh) ] || { echo \("runtime_path_mismatch: " + .tool + " " + .version + " is not at " + .install_path + ", where the server has it" | @sh) >&2; exit 1; }",
            (if (.settings.home // "") != "" then
               # home and version are validated: no quote, $ or backquote.
               "dpanel_link \"\(.settings.home)/rustup/toolchains/\(.version)-$triple/bin\" \($dir | @sh)"
             else
               "dpanel_link \"$(cd / && mise bin-paths \($tool | @sh) | grep \"^/\" || true)\" \($dir | @sh)"
             end),
            (.settings.global_packages // [] | .[] as $package
             | "(PATH=\(($dir + "/bin:") | @sh)\"$PATH\" npm install --global --no-fund --no-audit \($package | @sh))")
        end' "$STATE/spec.json"
  } >"$ctr/runtimes.sh"
  croot sh "$CTR_DIR/runtimes.sh" || die "Could not install the runtimes the definition declares."
  rm -f "$ctr/runtimes.sh" "$ctr/mise-config.toml"
  local prefix="" dir
  while IFS= read -r dir; do
    prefix="${prefix}${dir}:"
  done < <(jq -r '.runtimes[] | select(.tool != "") | .path + "/bin"' "$STATE/spec.json")
  BUILD_PATH="${prefix}${DEFAULT_PATH}"
}

# The build variables file, as the server writes it: KEY='value' lines that
# every command reads with `set -a; . file; set +a`. DPANEL_SYSTEM_GIT_TOKEN
# is the job's own GITHUB_TOKEN (contents: read).
write_build_variables() {
  local file="$STATE/ctr/build.env"
  jq -r --arg git_token "${DPANEL_GITHUB_TOKEN:-}" '
    (.variables + (if $git_token == "" then [] else [{key: "DPANEL_SYSTEM_GIT_TOKEN", value: $git_token}] end))
    | reverse | unique_by(.key)[]
    | "\(.key)=\(.value | @sh)"' "$STATE/spec.json" >"$file"
  chmod 600 "$file"
  if [[ "$BUILD_UID" != "$(id -u)" ]]; then
    croot chown "$BUILD_UID:$BUILD_GID" "$CTR_DIR/build.env"
  fi
  printf 'Build variables: %s\n' "$(spec '[.variables[].key] | if length == 0 then "none" else join(", ") end')"
}

# record_failure <index> <name> <exit code> [log file] [code] [message]:
# records a failure for the report: the step (index -1 outside the steps),
# the exit code and the last lines of its output with every masked value
# replaced by ***. Outside the steps it also records a code (checkout_failed,
# setup_failed, pack_failed, release_asset_upload_failed, ...) and a message
# of at most 300 characters (contract §1.5).
record_failure() {
  local index=$1 name=$2 exit_code=$3 log_file=${4:-} code=${5:-} message=${6:-} tail_text=""
  if [[ -n "$log_file" && -f "$log_file" ]]; then
    tail_text=$(tail -n "$LOG_TAIL_LINES" "$log_file" | jq -R -s -r \
      --slurpfile secrets "$STATE/private/secrets.json" --argjson max "$LOG_TAIL_MAX_BYTES" '
      reduce ($secrets[0] // [])[] as $s (.; split($s) | join("***"))
      | gsub("[\u0001-\u0008\u000b-\u001f\u007f]"; "")
      | split("\n")
      | until((join("\n") | utf8bytelength) <= $max or length <= 1; .[1:])
      | join("\n")
      | if utf8bytelength > $max then .[-($max / 4 | floor):] else . end')
  fi
  if ((index < 0)); then
    [[ -n "$code" ]] || code="${name//[^a-z0-9]/_}_failed"
    [[ -n "$message" ]] || message=$(cat "$STATE/last_error" 2>/dev/null || true)
    [[ -n "$message" ]] || message="The build failed during $name."
  fi
  jq -n --argjson index "$index" --arg name "$(one_line "$name")" --argjson exit_code "$exit_code" --arg tail "$tail_text" \
    --arg code "$code" --arg message "$message" --slurpfile secrets <(cat "$STATE/private/secrets.json" 2>/dev/null || echo '[]') '
    {step_index: $index, step_name: $name[:128], exit_code: $exit_code, log_tail: $tail}
    + (if $index < 0 then
         {code: $code,
          message: (reduce ($secrets[0] // [])[] as $s ($message; split($s) | join("***"))
                    | gsub("[\u0000-\u001f\u007f]"; " ") | .[:300])}
       else {} end)' >"$STATE/failure.json"
}

# Seconds until dPanel's deadline (0 when it gave none).
seconds_left() {
  local deadline end now
  deadline=$(spec .deadline)
  now=$(date +%s)
  if [[ -z "$deadline" ]] || ! end=$(date -u -d "$deadline" +%s 2>/dev/null); then
    printf 0
    return
  fi
  if ((end - now > 1)); then printf '%s' $((end - now)); else printf 1; fi
}

run_steps() {
  local count dir workdir i j name n status log_file left
  count=$(spec '.steps | length')
  workdir=$(spec .workdir)
  dir=$(spec .path)
  [[ -n "$workdir" && "$workdir" != "." ]] && dir="${dir%/}/${workdir#./}"
  dir=${dir%/}
  cexec / test -d "$dir" || die "The definition's workdir ($workdir) does not exist in the repository at this commit."
  if ((count == 0)); then
    log "the definition has no build steps; packing the checkout as it is"
    return 0
  fi
  log_file="$STATE/private/step.log"
  for ((i = 0; i < count; i++)); do
    name=$(one_line "$(spec ".steps[$i].name")")
    [[ -n "$name" ]] || name="Build step $((i + 1))"
    n=$(spec ".steps[$i].commands | length")
    set_where "$name" "$i"
    send_event event_step "$i" "$name" started
    for ((j = 0; j < n; j++)); do
      {
        printf 'set -a; . %s/build.env; set +a\n' "$CTR_DIR"
        spec ".steps[$i].commands[$j]"
      } >"$STATE/ctr/command.sh"
      chmod 644 "$STATE/ctr/command.sh"
      printf '::group::%s\n' "$(escape_data "$name ($((j + 1))/$n)")"
      left=$(seconds_left)
      set +e
      if ((left > 0)); then
        timeout --kill-after=10 "$left" docker exec -u "$BUILD_UID:$BUILD_GID" -w "$dir" \
          -e "HOME=$BUILD_HOME" -e "USER=$BUILD_USER" -e "LOGNAME=$BUILD_USER" \
          -e "PATH=$BUILD_PATH" -e "XDG_CACHE_HOME=$BUILD_HOME/.cache" \
          "$(container)" /bin/sh "$CTR_DIR/command.sh" 2>&1 | tee "$log_file"
      else
        cexec "$dir" /bin/sh "$CTR_DIR/command.sh" 2>&1 | tee "$log_file"
      fi
      status=${PIPESTATUS[0]}
      set -e
      printf '::endgroup::\n'
      if [[ -e "$STATE/cancelled" ]]; then
        stop_cleanly
      fi
      if ((status != 0)); then
        record_failure "$i" "$name" "$status" "$log_file"
        event_step "$i" "$name" failed >/dev/null || true
        ((left > 0 && status == 124)) && die "Build step \"$name\" ran past dPanel's deadline for this build."
        die "Build step \"$name\" failed (exit code $status)."
      fi
    done
    send_event event_step "$i" "$name" succeeded
  done
  rm -f "$log_file" "$STATE/ctr/command.sh"
}

# ---------------------------------------------------------------- package

# Refuses what the server would refuse, with a clearer message: special
# files, and links that leave the application folder unless they point into
# a declared runtime's path or install_path and the target exists there
# (runtime path rule: the server has the runtime at the same place).
check_tree() {
  local src="$STATE/src" target link dest resolved bad relative prefix allowed
  local -a runtime_paths=()
  target=$(spec .path)
  bad=$(find "$src" -path "$src/.git" -prune -o \( -type b -o -type c -o -type p -o -type s \) -print | head -n 1)
  [[ -z "$bad" ]] || die "The build left a device, pipe or socket file (${bad#"$src"/}); remove it in the build commands."
  mapfile -t runtime_paths < <(jq -r '.runtimes[] | .path, .install_path | select(. != "")' "$STATE/spec.json")
  while IFS= read -r -d '' link; do
    dest=$(readlink "$link")
    relative=${link#"$src"}
    # Where the link points, as an absolute path in the build container
    # (the application folder is at the server's path there).
    if [[ "$dest" == /* ]]; then
      resolved=$(realpath -m -s "$dest")
    else
      resolved=$(realpath -m -s "$target$(dirname "$relative")/$dest")
    fi
    [[ "$resolved" == "$target" || "$resolved" == "$target"/* ]] && continue
    allowed=false
    for prefix in "${runtime_paths[@]}"; do
      if [[ "$resolved" == "$prefix" || "$resolved" == "$prefix"/* ]]; then
        croot test -e "$resolved" && allowed=true
        break
      fi
    done
    [[ "$allowed" == true ]] && continue
    die "The link ${relative#/} points outside the application folder (to $resolved); the server would refuse the build."
  done < <(find "$src" -path "$src/.git" -prune -o -type l -print0)
}

package() {
  local src="$STATE/src" out="$STATE/out" archive size sha max head
  head=$(git -C "$src" rev-parse HEAD 2>/dev/null || cat "$STATE/head")
  [[ "$head" == "$(spec .commit)" ]] || die "The build changed the checked-out commit (now $head)."
  check_tree
  [[ -d "$src/$MANIFEST_NAME" ]] && die "The repository has a folder named $MANIFEST_NAME; dPanel needs that name for the build manifest."
  rm -f "$src/$MANIFEST_NAME"
  # dPanel's manifest, verbatim (contract §1.3).
  jq '.manifest' "$STATE/spec.json" >"$src/$MANIFEST_NAME"
  chmod 644 "$src/$MANIFEST_NAME"
  mkdir -p "$out"
  archive="$out/$(spec .output.name)"
  rm -f "$archive"
  # The whole working tree without .git, paths relative to the application
  # folder, no owners, hard links stored as files (iac-modules prebuilt.yml).
  tar --create --gzip --file "$archive" --directory "$src" \
    --sort=name --numeric-owner --owner=0 --group=0 --hard-dereference \
    --anchored --exclude=./.git . || die "Could not pack the build."
  size=$(stat -c %s "$archive")
  max=$(spec '.output.max_bytes | floor')
  ((size <= max)) || die "The build is $size bytes; the limit is $max bytes."
  sha=$(sha256sum "$archive" | cut -d' ' -f1)
  jq -n --arg sha "$sha" --argjson size "$size" --arg archive "$archive" --arg commit "$head" \
    '{sha256: $sha, size_bytes: $size, archive: $archive, commit: $commit}' >"$STATE/package.json"
  set_output archive-path "$archive"
  set_output sha256 "$sha"
  set_output size "$size"
  log "packed the $(spec .target.os)/$(spec .target.arch) build: $size bytes, sha256 $sha"
}

# upload_failed <code> <HTTP status> <sentence>: fails the build at the
# upload (step index -1) with a stable error code and GitHub's status.
upload_failed() {
  local message="$1: $3 (GitHub answered HTTP $2)."
  record_failure -1 upload 1 "" "$1" "$message"
  set_output error-code "$1"
  die "$message"
}

# Uploads the archive with one POST to the upload URL dPanel gave, with the
# job's GITHUB_TOKEN (contents: write). Never creates, edits or deletes a
# release or another asset. Retries network errors, 5xx and 429; a 422
# means an asset of that name exists (another run uploaded it).
upload_output() {
  local archive url answer headers hdr code=000 waited=0 delay sha size id
  archive=$(jq -r .archive "$STATE/package.json")
  sha=$(jq -r .sha256 "$STATE/package.json")
  size=$(jq -r .size_bytes "$STATE/package.json")
  url=$(spec .output.upload_url)
  [[ -n "${DPANEL_GITHUB_TOKEN:-}" ]] ||
    upload_failed release_asset_upload_failed 0 "There is no GitHub token to upload the build with"
  answer="$STATE/tmp/upload-answer.json"
  headers="$STATE/tmp/upload-headers"
  log "uploading $(spec .output.name) to the draft release $(spec .output.container_name)"
  while :; do
    hdr=$(mktemp "$STATE/tmp/upload-hdr.XXXXXX")
    printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\nContent-Type: %s\nUser-Agent: dpanel-build-action/%s\n' \
      "$DPANEL_GITHUB_TOKEN" "$(spec .output.content_type)" "$DPANEL_BUILD_ACTION_VERSION" >"$hdr"
    # -T streams the file (never read into memory) and sets Content-Length.
    code=$(curl -sS -o "$answer" -D "$headers" -w '%{http_code}' --max-time 3600 -X POST -H @"$hdr" \
      -T "$archive" "$url" 2>/dev/null) || code=000
    rm -f "$hdr"
    case "$code" in
      000 | 5??) delay=$((waited < 10 ? 5 : 20)) ;;
      429)
        delay=$(tr -d '\r' <"$headers" | awk -F': *' 'tolower($1) == "retry-after" && $2 ~ /^[0-9]+$/ {print $2; exit}')
        delay=${delay:-15}
        ((delay > 60)) && delay=60
        ;;
      *) break ;;
    esac
    ((waited + delay > ${DPANEL_RETRY_SECONDS:-120})) && break
    log "the upload answered HTTP $code; trying again in ${delay}s"
    sleep "$delay"
    waited=$((waited + delay))
  done
  case "$code" in
    200 | 201) ;;
    422) upload_failed release_asset_upload_failed 422 "An asset named $(spec .output.name) is already in the draft release (another run uploaded it)" ;;
    *) upload_failed release_asset_upload_failed "$code" "Could not upload the build to the draft release $(spec .output.container_name): $(one_line "$(jq -r '(.message // empty) | strings' "$answer" 2>/dev/null || true)")" ;;
  esac
  id=$(jq -r '(.id // empty) | numbers' "$answer" 2>/dev/null || true)
  [[ "$id" =~ ^[0-9]+$ ]] || upload_failed release_asset_upload_failed "$code" "GitHub's answer to the upload has no asset ID"
  # GitHub must have stored exactly this archive.
  jq -e --argjson size "$size" --arg digest "sha256:$sha" \
    '.size == $size and (.state // "uploaded") == "uploaded" and ((.digest // $digest) == $digest)' "$answer" >/dev/null ||
    upload_failed release_asset_mismatch "$code" "GitHub stored something else than the build (size, state or SHA-256 differs)"
  printf '%s\n' "$id" >"$STATE/uploaded"
  set_output output-id "$id"
  log "uploaded the build: asset $id, $size bytes, sha256 $sha"
}

# ---------------------------------------------------------------- commands

cleanup_prepare() {
  local code=$?
  if [[ -s "$STATE/container" ]]; then
    docker rm -f "$(container)" >/dev/null 2>&1 || true
  fi
  if ((code != 0)) && [[ -e "$STATE/claimed" && ! -e "$STATE/failure.json" ]]; then
    record_failure "$(cat "$STATE/where_index" 2>/dev/null || echo -1)" \
      "$(cat "$STATE/where" 2>/dev/null || echo setup)" 1 || true
  fi
  # The build variables and every other secret are gone before upload.
  rm -rf "$STATE/ctr" "$STATE/private"
  return "$code"
}

cmd_prepare() {
  require_tools curl jq git tar gzip sha256sum docker base64 realpath timeout
  validate_inputs
  rm -rf "$STATE"
  init_state
  trap cleanup_prepare EXIT
  set_where claim

  client_claim "$STATE/spec.json"
  : >"$STATE/claimed"
  spec '.report_log_tail' >"$STATE/report_log_tail"
  set_where setup
  validate_spec
  mask_secrets
  start_heartbeat

  BUILD_USER=$(spec .user)
  BUILD_HOME=$(spec .home)
  [[ -n "$BUILD_HOME" ]] || BUILD_HOME="/home/$BUILD_USER"
  BUILD_PATH=$DEFAULT_PATH
  local runner_arch target_arch strategy
  runner_arch=$(normalize_arch "$(uname -m)")
  target_arch=$(spec .target.arch)
  strategy=$(spec .strategy)
  log "build $DPANEL_BUILD_ID for $(spec .target.key) ($strategy) on a $(uname -m) runner"
  if [[ "$strategy" == native ]]; then
    [[ "$runner_arch" == "$target_arch" ]] ||
      die "This runner is $(uname -m), but the build targets $target_arch. Builds run on a runner of the target's architecture unless the definition opts in to cross-compiling."
    CONTAINER_ARCH=$target_arch
  else
    # Cross-compiling: the definition opted in; its own commands target
    # DPANEL_TARGET_ARCH from a container of the runner's architecture.
    CONTAINER_ARCH=$runner_arch
    log "cross-compiling for $target_arch on $runner_arch (the definition opted in)"
  fi

  set_where checkout
  send_event event_phase checkout
  checkout
  set_where setup
  send_event event_phase setup
  start_container
  setup_container
  install_runtimes
  write_build_variables
  send_event event_phase build
  run_steps
  set_where pack
  send_event event_phase pack
  package
  set_where upload
  send_event event_phase upload
  upload_output
  : >"$STATE/prepared"
}

cmd_report() {
  if [[ ! -d "$STATE" ]]; then
    log "nothing to report"
    return 0
  fi
  stop_heartbeat
  init_state
  if [[ ! -e "$STATE/claimed" ]]; then
    log "the build was not claimed; nothing to report to dPanel"
    rm -rf "$STATE"
    return 0
  fi
  if [[ -e "$STATE/cancelled" ]]; then
    log "dPanel stopped this build; nothing to report"
    rm -rf "$STATE"
    return 0
  fi
  local body="$STATE/tmp/result.json" status code allow_tail
  allow_tail=$(cat "$STATE/report_log_tail" 2>/dev/null || echo true)
  [[ "$allow_tail" == false ]] || allow_tail=true
  if [[ -e "$STATE/prepared" && -s "$STATE/uploaded" ]]; then
    status=succeeded
    jq -n --slurpfile pkg "$STATE/package.json" --argjson output_id "$(cat "$STATE/uploaded")" '
      $pkg[0] as $p
      | {status: "succeeded", commit: $p.commit,
         archive: {sha256: $p.sha256, size_bytes: $p.size_bytes},
         output: {id: $output_id}}' >"$body"
  else
    status=failed
    if [[ ! -s "$STATE/failure.json" ]]; then
      if [[ -e "$STATE/prepared" ]]; then
        record_failure -1 upload 1
      else
        record_failure "$(cat "$STATE/where_index" 2>/dev/null || echo -1)" "$(cat "$STATE/where" 2>/dev/null || echo setup)" 1
      fi
    fi
    jq -n --slurpfile failure "$STATE/failure.json" --arg commit "$(cat "$STATE/head" 2>/dev/null || true)" \
      --arg build_commit "${DPANEL_BUILD_COMMIT:-}" --argjson tail "$allow_tail" '
      $failure[0] as $f
      | {status: "failed", commit: (if $commit != "" then $commit else $build_commit end),
         failure: ({step_index: $f.step_index, step_name: $f.step_name, exit_code: $f.exit_code}
                   + (if $f.code then {code: $f.code, message: $f.message} else {} end)
                   + (if $tail and $f.log_tail != "" then {log_tail: $f.log_tail} else {} end))}' >"$body"
  fi
  code=$(client_result "$body")
  if [[ "$code" == stopped ]]; then
    printf '::notice::%s\n' "dPanel stopped this build before its result (cancelled, timed out or replaced by a newer deploy)."
    set_output status stopped
    rm -rf "$STATE"
    return 0
  fi
  set_output status "$status"
  if [[ "$status" == succeeded ]]; then
    set_output output-id "$(cat "$STATE/uploaded")"
    set_output sha256 "$(jq -r .sha256 "$STATE/package.json")"
    set_output size "$(jq -r .size_bytes "$STATE/package.json")"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        printf '### dPanel build %s\n\n' "$DPANEL_BUILD_ID"
        # shellcheck disable=SC2016 # literal backticks (Markdown)
        printf -- '- Size: %s bytes\n- SHA-256: `%s`\n- Release asset: %s\n' \
          "$(jq -r .size_bytes "$STATE/package.json")" "$(jq -r .sha256 "$STATE/package.json")" "$(cat "$STATE/uploaded")"
      } >>"$GITHUB_STEP_SUMMARY"
    fi
  fi
  rm -rf "$STATE"
  [[ "$code" == 2?? ]] || die "dPanel did not record the result of this build (HTTP $code)."
  log "reported $status to dPanel"
  [[ "$status" == succeeded ]]
}

main() {
  case "${1:-}" in
    prepare) cmd_prepare ;;
    report) cmd_report ;;
    heartbeat) cmd_heartbeat ;;
    *)
      printf 'usage: %s prepare|report\n' "$0" >&2
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
