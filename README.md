# dPanel build action

Build your [dPanel](https://dnocs.devetek.app) application on GitHub Actions
instead of on the server that runs it. Your server then only downloads the
finished build, so your live application stays fast while you deploy.

The action runs **your own build commands**, the ones in your application's
definition in dPanel, exactly as your server would run them. It contains no
language or framework logic.

No secret is stored anywhere: the run proves itself to dPanel with GitHub's
OIDC token, and dPanel checks that it comes from your repository, your
workflow file and the run dPanel started.

## Use it

You don't write the workflow yourself. In dPanel, open your application →
**Settings** → **Where dPanel builds this app** → **GitHub Actions**. dPanel
then either opens a pull request that adds `.github/workflows/dpanel-build.yml`
to your repository, or shows you the file to add yourself (also
`dnocs application update --id <id> --print-workflow`). Merge it to your
default branch and to the branch you deploy, and deploy as usual.

The file looks like this (`templates/dpanel-build.pinned.yml`):

```yaml
permissions:
  contents: write
  id-token: write

jobs:
  build:
    runs-on: ${{ fromJSON(inputs.runner) }}
    timeout-minutes: 120
    steps:
      - uses: dPanel-ID/build-action@<40-character commit SHA>
        with:
          build: ${{ inputs.build }}
          commit: ${{ inputs.commit }}
          nonce: ${{ inputs.nonce }}
          workflow-version: "2"
          dpanel-url: https://pawon.devetek.app
```

It runs only when dPanel starts it (`workflow_dispatch`); pushes and pull
requests never start it.

## What happens in a run

1. **Claim.** The action asks GitHub for an OIDC token (audience
   `dpanel-build`) and sends it to dPanel with the build ID and nonce from the
   workflow inputs, plus the runner's `uname -s` and `uname -m`. dPanel
   answers with the build: your definition's build steps and folder, your
   build variables, the runtimes your definition declares and the target
   (operating system, architecture, C library, distribution) of the server the
   build is for.
2. **Mask.** Your build variables and any token are masked in the run log
   (`::add-mask::`, each line of a multi-line value) before anything runs.
   dPanel marks each variable: only the ones it marks as public stay
   readable, which are its own platform facts (`DPANEL_TARGET_*`,
   `DPANEL_BUILD_*`, such as `linux` or `amd64`). A variable without a mark,
   or with an unexpected one, is masked. Values shorter than 4 characters
   (such as `0` or `yes`) are not masked, because GitHub would then blank out
   those strings everywhere in the log; keep real secrets longer than that.
3. **Check out** the exact commit with plain `git` and the job's own token.
4. **Build** inside a container of the target distribution (for example
   `ubuntu:24.04`), with your checkout at the same absolute path and as a
   user of the same name as on your server. Runtimes your definition declares
   are installed exactly as dPanel describes its server installer: their OS
   packages (apt), [mise](https://mise.jdx.dev) at the version and SHA-256
   dPanel sends, with dPanel's mise environment, the runtime's mise plugin
   when it has one, and the runtime's settings (see
   [Runtime settings](#runtime-settings)). A setting the action does not
   know fails the build rather than build something your server would not
   run. A runtime that is not installed with mise (such as `docker`) is left
   to the image or your build. Every runtime is installed at **exactly your
   server's absolute paths** (the paths dPanel sends: mise's installs folder
   and `/opt/dpanel/runtimes/<name>/<version>`), so output that links into a
   runtime, such as a Python virtualenv's interpreter, points at the same
   place on your server. The build variables reach each
   command from a 0600 file, never from a command line. Each step runs with
   `sh`, in order; the first failing command stops the build. Nothing is added,
   dropped or reordered.
5. **Heartbeat.** A background loop tells dPanel the build is alive every 30
   seconds (at most every 60), so a long silent step is not mistaken for a
   stalled build. If dPanel answers that the build was stopped (cancelled,
   timed out, or replaced by a newer deploy), the action stops at once,
   uploads and reports nothing, and ends the job without failing it (output
   `stopped=true` / `status=stopped`).
6. **Pack** the whole working tree, without `.git` and without the variables
   file, into one `dpanel-build.tar.gz`, with dPanel's manifest
   `.dpanel-build.json` at its root (see [The archive](#the-archive)).
7. **Upload** it as one asset of the **draft release** dPanel made for this
   deploy (`dpanel-build-<artifact ID>`), named by the target
   (`linux-amd64-glibc-ubuntu-24.04.tar.gz`): one `POST` to the upload
   address dPanel gives, with the job's own token. The action checks first
   that the address is exactly that release and asset in your repository,
   and it never creates, edits or deletes a release or any other asset;
   dPanel does that. Network errors, `5xx` and `429` are retried; any other
   answer fails the build with the code `release_asset_upload_failed` and
   GitHub's status (`422`: another run already uploaded that asset). The
   action then checks that GitHub stored exactly this file (size and
   SHA-256), or fails with `release_asset_mismatch`.
8. **Report** to dPanel: the archive's SHA-256 and size and the asset's ID;
   or, on failure, the failed step, its exit code and (unless
   dPanel turned it off) its last 50 lines, at most 8 KiB, with every masked
   value replaced by `***`.

The target platform decides how it builds: a build for an `arm64` server runs
on an `arm64` runner (`ubuntu-24.04-arm`), in an `arm64` container. The action
refuses to build for another architecture than the runner's, unless dPanel's
answer says your definition opted in to cross-compiling.

Your server then downloads the asset, checks its size and SHA-256 against
the values dPanel recorded from GitHub, checks the manifest and every program's CPU
architecture and libraries, and unpacks it. If anything does not match, it
builds on the server or stops the deploy, as you chose in Settings.

## Inputs and outputs

| Input | Required | Meaning |
| --- | --- | --- |
| `build` | yes | dPanel build ID (`rb_` + 20 characters), from the workflow input |
| `commit` | yes | full 40-character commit SHA to build, from the workflow input |
| `nonce` | yes | one-time value (64 hex characters), from the workflow input |
| `workflow-version` | no, `1` | version in the workflow file's `# Managed by dPanel. Version N.` header; dPanel accepts `2` and newer |
| `dpanel-url` | yes | dPanel API address, `https://` only |
| `github-token` | no, `github.token` | the job's own token: checks out the commit, uploads the build to dPanel's draft release (needs `contents: write`), and is given to the build as `DPANEL_SYSTEM_GIT_TOKEN` |

| Output | Meaning |
| --- | --- |
| `status` | `succeeded`, `failed`, or `stopped` (dPanel stopped or replaced the build) |
| `output-id` | ID of the release asset the build was uploaded as |
| `sha256` | SHA-256 of the uploaded `.tar.gz`, the value servers check |
| `size` | size of the uploaded `.tar.gz` in bytes |
| `error-code` | when the upload failed: `release_asset_upload_failed` or `release_asset_mismatch` |

A failure outside your build steps is reported to dPanel with a code
(`checkout_failed`, `setup_failed`, `pack_failed`,
`release_asset_upload_failed`, `release_asset_mismatch`) and a short masked
message; dPanel then builds on the server or stops the deploy, as you chose.
A failed build step never falls back: it would fail on the server too.

## Runtime settings

dPanel sends each declared runtime as its server installer (iac-modules
`dpanel-runtime`) installs it: `tool` (the mise tool), the exact `version`,
`plugin`, `os_packages` and `settings`, the installer's other variables for
that runtime. The action applies these settings, with the installer's
meaning, and refuses any other:

| Setting | What the action does |
| --- | --- |
| `global_packages` | `npm install --global` each package into the runtime |
| `profile`, `components` | install options of the tool: `mise install <tool>[profile=…,components=…]@<version>` |
| `home` | the tool's shared store: mise settings `<tool>.rustup_home` and `<tool>.cargo_home` under it, and the runtime's bin folder is the toolchain's own, `<home>/rustup/toolchains/<version>-<triple>/bin`, as on the server |

## The archive

One `.tar.gz` per target, uploaded as the asset named by the target key
(`linux-amd64-glibc-ubuntu-24.04.tar.gz`) of dPanel's draft release
`dpanel-build-<artifact ID>`. GitHub stores it as it is (no zip around it)
and records its SHA-256, which servers verify:

- a gzip tar of the whole working tree after the build, paths relative to the
  application folder (`./...`), no `.git`, no owners (`0:0`), hard links
  stored as files, normal file modes;
- no device, pipe or socket files, and no symbolic link pointing outside the
  application folder, except into a runtime your definition declares (its
  `path` or `install_path`) where the target exists, such as a virtualenv's
  `python3 -> /opt/dpanel/runtimes/python/3.12.16/bin/python3`. The action
  refuses any other link before packing, as the server would;
- `.dpanel-build.json` at its root: dPanel's manifest, written verbatim:

```json
{
  "version": 1,
  "application_id": "145",
  "build_id": "rb_d4kq2m1t0e8g6h3j5abc",
  "commit": "db951b0d96b1f8ad5dfa18901f4e63f81ce52c44",
  "target": {
    "os": "linux", "arch": "amd64", "libc": "glibc",
    "distro": "ubuntu", "distro_version": "24.04", "libc_version": "2.39"
  }
}
```

The server installs it with the `prebuilt.yml` task of dPanel's
`dpanel-build` role, which refuses a manifest for another application, build,
commit or target.

## For security reviewers

### Permissions

The workflow asks for two permissions and nothing else:

| Permission | Why |
| --- | --- |
| `contents: write` | check out the commit, and upload the build to the draft release dPanel made (GitHub allows release uploads only with `contents: write`) |
| `id-token: write` | get the OIDC token that proves the run to dPanel |

**What `contents: write` allows.** For as long as the job runs, the job's
token could also push commits and tags and change releases in this
repository. The action uses it for exactly two things: the checkout and
one `POST` to the upload address of dPanel's draft release, which it checks
names that release and that asset in this repository before sending
anything. It never pushes, never creates, edits or deletes a release, tag
or other asset, and never calls another repository. The token expires when
the job ends.

What keeps the permission in check, and what a strict organisation can add:

- The workflow runs only when dPanel dispatches it (`workflow_dispatch`):
  never on push or pull requests, so forks never get the token.
- The action is pinned to a full commit SHA, or is your own reviewed copy
  (`fork`), or is the script inside your own workflow file (`inline`): the
  code holding the token is exactly the code you reviewed.
- The build steps are your repository's own definition: anyone who can edit
  them can already push to the repository.
- A GitHub environment with protection rules (required reviewers, allowed
  branches) can gate every run: set "Run in GitHub environment" in dPanel.
- Branch protection and rulesets on your branches and tags still apply to
  the job's token (it cannot push past them), and draft releases create no
  tag and notify no watcher.

### What runs

- `action.yml`: a composite action of two steps, `dpanel-build.sh prepare`
  and `dpanel-build.sh report`. It uses no other action.
- `dpanel-build.sh`: one bash script, about 950 lines, using only `bash`,
  `curl`, `jq`, `git`, `tar`, `gzip`, `sha256sum` and `docker`. No npm
  package, no download of other code except:
  - the container image dPanel names for your target distribution, pulled
    from its public registry (for example `ubuntu:24.04`);
  - inside that container, the distribution's own packages (`ca-certificates
    curl git xz-utils unzip libatomic1` and the OS packages dPanel lists
    for your runtimes) and, only when your definition declares runtimes,
    mise from its GitHub release at the version dPanel sends, checked
    against the SHA-256 dPanel sends, any mise plugin dPanel names (by URL
    and commit), and the runtimes mise installs.
- Your own build commands.

### What leaves your organisation, and to whom

| Data | Goes to | When |
| --- | --- | --- |
| Source code | nowhere: checked out on your runner only | |
| OIDC token (signed: repository, owner, workflow, run, ref, environment) | dPanel API | every call |
| Runner `uname -s` / `uname -m`, action version | dPanel API | claim |
| Step names, step status, phase | dPanel API | while building |
| Last 50 lines (8 KiB) of a failed step, masked | dPanel API | on failure, unless dPanel's answer turns it off |
| Archive SHA-256 and size, release asset ID | dPanel API | at the end |
| The built output | a draft release in your own repository (only people with write access see drafts) | upload |

Build variables travel only from dPanel to the run. They are never sent back
to dPanel, never printed and never packed. **A value you transform** (base64,
part of a URL) **escapes masking**: don't print it in your build commands,
especially in public repositories, whose run logs everyone can read.

### Pin, fork or inline

- **Pinned** (default, `templates/dpanel-build.pinned.yml`): the action by its
  full 40-character commit SHA. This works with the "require actions to be
  pinned to a full-length commit SHA" policy, and you review exactly the
  code that runs. A new version reaches you as a pull request from dPanel, or
  as a new file to copy.
- **Fork** (`templates/dpanel-build.fork.yml`): for organisations that allow
  only their own actions. Fork or mirror this repository into your
  organisation, review it, and point the workflow at your copy by full SHA
  (`your-org/dpanel-build-action@<sha>`). In dPanel: Settings → organisation
  options → "Use our copy of the action". A mirror needs nothing from
  dPanel-ID at run time. The Apache License 2.0 allows forks and mirrors.
- **Inline** (`templates/dpanel-build.inline.yml`): no action at all. The
  workflow file contains `dpanel-build.sh` verbatim, so the whole script is
  reviewed in your own repository. It is generated from the same script
  (`scripts/render-inline.sh`), and the self-test fails when the two differ.

To find the full SHA of a release: `git ls-remote
https://github.com/dPanel-ID/build-action refs/tags/<tag>` (or the commit you
reviewed), and use all 40 characters.

### Runners

GitHub-hosted runners work out of the box. Self-hosted runners need Linux,
Docker (or a Docker-compatible CLI), bash, curl, jq, git, GNU tar,
sha256sum and `timeout`, and network access to the dPanel API, the container
registry, the distribution's package mirrors and, for declared runtimes,
GitHub releases and the runtimes' download hosts.

## Development

```sh
python3 -m unittest discover -s tests -v   # Linux with Docker
shellcheck -x dpanel-build.sh scripts/*.sh
scripts/render-inline.sh                   # after every change to dpanel-build.sh
```

- `tests/mock_dpanel.py`: a mock of dPanel's runner API (claim, events,
  result) that checks the request shapes of the API contract, and of
  GitHub's release asset upload (any other GitHub call is recorded and
  refused, so the tests prove nothing else is touched).
- `tests/test_dpanel_build.py`: the script against the mock, with real Docker:
  success, every value masked before any step, failed step with a masked log
  tail, log tail turned off, refused claim, claim retried after 503 and 429,
  wrong architecture, a stopped or superseded build ending cleanly, a runtime
  without mise and its OS packages, runtime refusals (unknown setting, no mise,
  other package manager, plain-HTTP plugin, runtime paths elsewhere than the
  server's), links into a declared runtime kept (absolute and relative) and
  every other link refused, failure codes and messages, the
  upload (one request with the job token, retried on 503, refused with
  `release_asset_upload_failed` on 422, `release_asset_mismatch` when GitHub
  stored something else), an upload address for any other repository,
  release, asset, host or provider refused before building, bad inputs.
- `.github/workflows/self-test.yml`: on pull requests, the unit tests, then
  the real action (`uses: ./`) on `ubuntu-24.04` and `ubuntu-24.04-arm`
  building five example definitions (`tests/examples`: an interpreted app,
  a static binary, a JAR, one exercising every runtime field, and a Python
  virtualenv whose interpreter links into the runtime; test cases only). Each job creates its own draft release with the job token, lets the
  action upload to it, checks the asset (uploader, state, SHA-256, size) and
  the downloaded `.tar.gz` the way a server would, and deletes that release.

## License

[Apache License 2.0](LICENSE). Copyright 2026 dPanel-ID.
