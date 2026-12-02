#!/usr/bin/env bash
# Writes templates/dpanel-build.inline.yml: the workflow with no third-party
# action, whose first step writes dpanel-build.sh verbatim. One source, two
# packagings: run this after every change to dpanel-build.sh.
#
#   scripts/render-inline.sh          rewrite the template
#   scripts/render-inline.sh --check  fail when the template is out of date
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$root/dpanel-build.sh"
target="$root/templates/dpanel-build.inline.yml"

# A GitHub expression inside the script would be evaluated by Actions.
# shellcheck disable=SC2016 # a literal ${{
if grep -n '\${{' "$script"; then
  echo "dpanel-build.sh must not contain GitHub expressions (\${{ ... }})." >&2
  exit 1
fi
if grep -n '^DPANEL_BUILD_SCRIPT_END$' "$script"; then
  echo "dpanel-build.sh must not contain the here-document delimiter." >&2
  exit 1
fi

render() {
  cat <<'HEAD'
# Managed by dPanel. Version 1.
# dPanel starts this workflow when you deploy an application that builds on
# GitHub Actions. It holds no secret: it proves itself to dPanel with
# GitHub's OIDC token. Edit with care: dPanel needs the inputs, the
# permissions and the steps below.
#
# Inline flavour: the whole dPanel build script is in this file (the same
# script as dPanel-ID/build-action __DPANEL_BUILD_ACTION_VERSION__), so your
# organisation can review it here and allow no third-party action. The only
# action used is GitHub's own actions/upload-artifact, pinned to a full SHA.
name: dPanel build
run-name: dPanel build ${{ inputs.build }}

on:
  workflow_dispatch:
    inputs:
      build:
        description: dPanel build ID (set by dPanel)
        required: true
        type: string
      commit:
        description: Commit to build (set by dPanel)
        required: true
        type: string
      nonce:
        description: One-time value (set by dPanel)
        required: true
        type: string
      runner:
        description: Runner labels as a JSON list (set by dPanel)
        required: true
        type: string
        default: '["ubuntu-24.04"]'

permissions:
  contents: read
  id-token: write

concurrency:
  group: dpanel-build-${{ inputs.build }}
  cancel-in-progress: false

jobs:
  build:
    runs-on: ${{ fromJSON(inputs.runner) }}
    # environment: __DPANEL_BUILD_ENVIRONMENT__   (dPanel adds this line only when the application names a GitHub environment)
    timeout-minutes: 120
    env:
      DPANEL_URL: https://pawon.devetek.app
      DPANEL_BUILD_ID: ${{ inputs.build }}
      DPANEL_BUILD_COMMIT: ${{ inputs.commit }}
      DPANEL_BUILD_NONCE: ${{ inputs.nonce }}
      DPANEL_WORKFLOW_VERSION: "1"
    steps:
      - name: Write the dPanel build script
        shell: bash
        run: |
          cat > "$RUNNER_TEMP/dpanel-build.sh" <<'DPANEL_BUILD_SCRIPT_END'
HEAD
  sed -e 's/^/          /' -e 's/^ *$//' "$script"
  cat <<'TAIL'
          DPANEL_BUILD_SCRIPT_END

      - name: Build with dPanel
        id: prepare
        shell: bash
        env:
          DPANEL_GITHUB_TOKEN: ${{ github.token }}
        run: bash "$RUNNER_TEMP/dpanel-build.sh" prepare

      # GitHub's own action, pinned to the full commit SHA of v7.0.2.
      - name: Upload the build
        id: upload
        if: steps.prepare.outputs.stopped != 'true'
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2
        with:
          name: ${{ steps.prepare.outputs.artifact-name }}
          path: ${{ steps.prepare.outputs.archive-path }}
          retention-days: ${{ steps.prepare.outputs.retention-days }}
          compression-level: 0
          if-no-files-found: error

      - name: Report to dPanel
        if: always()
        shell: bash
        env:
          DPANEL_UPLOAD_OUTCOME: ${{ steps.upload.outcome }}
          DPANEL_ARTIFACT_ID: ${{ steps.upload.outputs.artifact-id }}
          DPANEL_ARTIFACT_DIGEST: ${{ steps.upload.outputs.artifact-digest }}
        run: bash "$RUNNER_TEMP/dpanel-build.sh" report
TAIL
}

if [[ "${1:-}" == --check ]]; then
  if ! diff -u "$target" <(render) >/dev/null; then
    echo "templates/dpanel-build.inline.yml is out of date: run scripts/render-inline.sh" >&2
    exit 1
  fi
  echo "templates/dpanel-build.inline.yml is up to date"
else
  render >"$target"
  echo "wrote templates/dpanel-build.inline.yml"
fi
