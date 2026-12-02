#!/usr/bin/env python3
"""Tests of dpanel-build.sh against the mock dPanel (tests/mock_dpanel.py).

They run the real script with real Docker on Linux: claim, checkout from a
local git repository, the build container, the steps, packing and the
report. The upload goes to the mock's copy of GitHub's release asset upload.

  python3 -m unittest discover -s tests -v

Needs Linux with bash, curl, jq, git, GNU tar, sha256sum and Docker. Set
DPANEL_TEST_IMAGE / DPANEL_TEST_DISTRO / DPANEL_TEST_DISTRO_VERSION to use
another image than ubuntu:24.04.
"""

import hashlib
import io
import json
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest

import mock_dpanel

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "dpanel-build.sh")
BUILD_ID = "rb_test0000000000000001"
NONCE = "ab" * 32
IMAGE = os.environ.get("DPANEL_TEST_IMAGE", "ubuntu:24.04")
DISTRO = os.environ.get("DPANEL_TEST_DISTRO", "ubuntu")
DISTRO_VERSION = os.environ.get("DPANEL_TEST_DISTRO_VERSION", "24.04")
ARCH = {"x86_64": "amd64", "aarch64": "arm64"}.get(platform.machine(), platform.machine())
OTHER_ARCH = "arm64" if ARCH == "amd64" else "amd64"
SECRET = "s3cr3t-Value-42"
ASSET_NAME = f"linux-{ARCH}-glibc-{DISTRO}-{DISTRO_VERSION}.tar.gz"
# The claim's per-variable mask flag (contract §1.3).
MASK_FLAG = "mask"
APP_PATH = "/home/alice/apps/shop"


def tools_present():
    if platform.system() != "Linux":
        return False
    for tool in ("bash", "curl", "jq", "git", "tar", "sha256sum", "docker"):
        if shutil.which(tool) is None:
            return False
    return subprocess.run(["docker", "info"], capture_output=True).returncode == 0


@unittest.skipUnless(tools_present(), "needs Linux with Docker, curl, jq, git and GNU tar")
class BuildActionTest(unittest.TestCase):

    def setUp(self):
        base = os.environ.get("DPANEL_TEST_TMP") or None
        self.tmp = tempfile.mkdtemp(prefix="dpanel-build-test-", dir=base)
        self.record = os.path.join(self.tmp, "requests.jsonl")
        self.commit = self.make_repository()
        self.server = None

    def tearDown(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    # ------------------------------------------------------------ fixtures

    def make_repository(self):
        """A bare repository GITHUB_REPOSITORY points at, with an app/ folder."""
        work = os.path.join(self.tmp, "work")
        os.makedirs(os.path.join(work, "app"))
        with open(os.path.join(work, "app", "index.txt"), "w") as handle:
            handle.write("source\n")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", work]
        subprocess.run(["git", "init", "-q", work], check=True)
        subprocess.run(git + ["add", "."], check=True)
        subprocess.run(git + ["commit", "-q", "-m", "fixture"], check=True)
        bare = os.path.join(self.tmp, "server", "acme", "shop.git")
        os.makedirs(os.path.dirname(bare))
        subprocess.run(["git", "clone", "-q", "--bare", work, bare], check=True)
        subprocess.run(["git", "-C", bare, "config", "uploadpack.allowAnySHA1InWant", "true"], check=True)
        return subprocess.run(git + ["rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()

    def claim(self, steps, **extra):
        target = {"os": "linux", "arch": ARCH, "arch_uname": platform.machine(), "libc": "glibc",
                  "libc_version": "unknown", "distro": DISTRO, "distro_version": DISTRO_VERSION,
                  "key": f"linux/{ARCH}/glibc/{DISTRO}-{DISTRO_VERSION}"}
        target.update(extra.pop("target", {}))
        manifest_target = {k: target[k] for k in ("os", "arch", "libc", "distro", "distro_version")}
        data = {
            "build_id": BUILD_ID, "application_id": "145", "commit": self.commit, "ref": "refs/heads/main",
            "target": target, "strategy": "native", "image": IMAGE, "path": APP_PATH, "user": "alice",
            "workdir": "app", "steps": steps,
            "variables": [
                # No flag: masked (fail safe).
                {"key": "GREETING", "value": "hello"},
                {"key": "API_KEY", "value": SECRET, MASK_FLAG: True},
                {"key": "CGO_ENABLED", "value": "0", MASK_FLAG: True},
                {"key": "PEM", "value": "-----BEGIN TEST KEY-----\nbXVsdGktbGluZS1zZWNyZXQ=\n-----END TEST KEY-----",
                 MASK_FLAG: True},
                # A flag that is not a boolean: masked (fail safe).
                {"key": "ODD_FLAG", "value": "odd-flag-value", MASK_FLAG: "false"},
                # dPanel's public platform facts, and any variable it marks false.
                {"key": "DPANEL_TARGET_ARCH", "value": target["arch"], MASK_FLAG: False},
                {"key": "DPANEL_BUILD_ENVIRONMENT", "value": "github_actions", MASK_FLAG: False},
                {"key": "PUBLIC_NAME", "value": "public-shop-name", MASK_FLAG: False},
            ],
            "runtimes": [],
            "mise": None,
            "output": {"provider": "github_release", "container_id": "214365870",
                       "container_name": "dpanel-build-812", "name": ASSET_NAME,
                       "upload_url": "http://127.0.0.1:{PORT}/repos/acme/shop/releases/214365870/assets?name=" + ASSET_NAME,
                       "content_type": "application/gzip", "max_bytes": 1073741824},
            "manifest": {"version": 1, "application_id": "145", "build_id": BUILD_ID, "commit": self.commit,
                         "target": manifest_target},
            "heartbeat_seconds": 5,
            "deadline": "2099-01-01T00:00:00Z",
        }
        data.update(extra)
        return data

    def start(self, claim, **case):
        case = {"claim": claim, "nonce": NONCE, **case}
        self.server, port = mock_dpanel.serve(case, self.record)
        # The upload URL points at the mock's GitHub, on the port it got.
        claim["output"]["upload_url"] = claim["output"]["upload_url"].replace("{PORT}", str(port))
        return port

    def env(self, port, **extra):
        env = {
            "PATH": os.environ["PATH"],
            "HOME": os.environ.get("HOME", "/tmp"),
            "DPANEL_STATE_DIR": os.path.join(self.tmp, "state"),
            "DPANEL_URL": f"http://127.0.0.1:{port}",
            "DPANEL_BUILD_ID": BUILD_ID,
            "DPANEL_BUILD_NONCE": NONCE,
            "DPANEL_BUILD_COMMIT": self.commit,
            "DPANEL_WORKFLOW_VERSION": "1",
            "DPANEL_GITHUB_TOKEN": "ghs_testtoken0123456789",
            "DPANEL_RETRY_SECONDS": "0",
            "ACTIONS_ID_TOKEN_REQUEST_URL": f"http://127.0.0.1:{port}/oidc?api-version=2.0",
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": mock_dpanel.OIDC_REQUEST_TOKEN,
            "GITHUB_SERVER_URL": "file://" + os.path.join(self.tmp, "server"),
            "GITHUB_REPOSITORY": "acme/shop",
            "GITHUB_OUTPUT": os.path.join(self.tmp, "output"),
            "RUNNER_TEMP": self.tmp,
        }
        env.update(extra)
        return env

    def run_script(self, command, env):
        return subprocess.run(["bash", SCRIPT, command], env=env, capture_output=True, text=True, timeout=900)

    def requests(self, path_suffix=None):
        if not os.path.exists(self.record):
            return []
        with open(self.record) as handle:
            entries = [json.loads(line) for line in handle]
        api = [e for e in entries if e["kind"] == "api"]
        return [e for e in api if path_suffix is None or e["path"].endswith(path_suffix)]

    def entries(self, kind):
        if not os.path.exists(self.record):
            return []
        with open(self.record) as handle:
            return [e for e in map(json.loads, handle) if e["kind"] == kind]

    def outputs(self):
        values = {}
        if os.path.exists(os.path.join(self.tmp, "output")):
            with open(os.path.join(self.tmp, "output")) as handle:
                for line in handle:
                    key, _, value = line.rstrip("\n").partition("=")
                    values[key] = value
        return values

    def prepare_and_keep_archive(self, env):
        result = self.run_script("prepare", env)
        archive = self.outputs().get("archive-path")
        kept = None
        if archive and os.path.exists(archive):
            kept = os.path.join(self.tmp, "kept.tar.gz")
            shutil.copy(archive, kept)
        return result, kept

    # --------------------------------------------------------------- tests

    def test_builds_packs_and_reports(self):
        steps = [
            {"name": "Facts", "commands": [
                'mkdir -p dist && printf "%s" "$GREETING" > dist/greeting.txt',
                'printf "%s %s %s %s %s" "$(id -un)" "$(pwd)" "$HOME" "$DPANEL_TARGET_ARCH" '
                '"${DPANEL_SYSTEM_GIT_TOKEN:+token}" > dist/facts.txt']},
            {"name": "Print", "commands": ['echo "key is $API_KEY"', "ln -s greeting.txt dist/link.txt"]},
        ]
        port = self.start(self.claim(steps))
        env = self.env(port)
        prepared, archive = self.prepare_and_keep_archive(env)
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assertIsNotNone(archive)
        if os.environ.get("DPANEL_TEST_KEEP_ARCHIVE"):
            # For a manual check with the server's verifier (README, Tests).
            shutil.copy(archive, os.environ["DPANEL_TEST_KEEP_ARCHIVE"])
            with open(os.environ["DPANEL_TEST_KEEP_ARCHIVE"] + ".commit", "w") as handle:
                handle.write(self.commit)

        self.assert_every_value_masked(prepared.stdout)

        claim = self.requests("/claim")[0]
        self.assertTrue(claim["auth_ok"])
        self.assertEqual(set(claim["body"]), {"build_id", "nonce", "workflow_version", "action_version", "runner"})
        self.assertEqual(claim["body"]["workflow_version"], 1)
        self.assertEqual(claim["body"]["runner"], {"os": "Linux", "arch": platform.machine()})

        with tarfile.open(archive) as tar:
            names = tar.getnames()
            self.assertTrue(all(n == "." or n.startswith("./") for n in names), names)
            self.assertFalse([n for n in names if n == "./.git" or n.startswith("./.git/")])
            self.assertFalse([n for n in names if n.endswith("build.env") or n.endswith("command.sh")])
            manifest = json.load(tar.extractfile("./.dpanel-build.json"))
            self.assertEqual(manifest, self.claim(steps)["manifest"])
            self.assertEqual(tar.extractfile("./app/dist/greeting.txt").read(), b"hello")
            facts = tar.extractfile("./app/dist/facts.txt").read().decode()
            self.assertEqual(facts, f"alice {APP_PATH}/app /home/alice {ARCH} token")
            member = tar.getmember("./app/index.txt")
            self.assertEqual(member.mode & 0o777, 0o644)
            self.assertEqual((member.uid, member.gid), (0, 0))
            self.assertTrue(tar.getmember("./app/dist/link.txt").issym())

        # One upload, of exactly this archive, to dPanel's draft release, with
        # the job's token; nothing else on GitHub was touched.
        with open(archive, "rb") as handle:
            data = handle.read()
        uploads = self.entries("upload")
        self.assertEqual(len(uploads), 1)
        self.assertEqual(uploads[0]["path"], "/repos/acme/shop/releases/214365870/assets")
        self.assertEqual(uploads[0]["name"], ASSET_NAME)
        self.assertEqual(uploads[0]["auth"], "Bearer ghs_testtoken0123456789")
        self.assertEqual(uploads[0]["content_type"], "application/gzip")
        self.assertEqual((uploads[0]["sha256"], uploads[0]["size"], uploads[0]["content_length"]),
                         (hashlib.sha256(data).hexdigest(), len(data), len(data)))
        self.assertEqual(self.entries("github_other"), [])
        self.assertEqual(self.outputs()["output-id"], "98765432")

        reported = self.run_script("report", env)
        self.assertEqual(reported.returncode, 0, reported.stdout + reported.stderr)
        result = self.requests("/result")[0]["body"]
        self.assertEqual(result, {
            "status": "succeeded", "commit": self.commit,
            "archive": {"sha256": hashlib.sha256(data).hexdigest(), "size_bytes": len(data)},
            "output": {"id": 98765432},
        })
        self.assertEqual(self.outputs()["status"], "succeeded")

        events = [r["body"] for r in self.requests("/events")]
        phases = [e["phase"] for e in events if e["type"] == "phase"]
        self.assertEqual(phases, ["checkout", "setup", "build", "pack", "upload"])
        steps_seen = [(e["step_index"], e["step_name"], e["status"]) for e in events if e["type"] == "step"]
        self.assertEqual(steps_seen, [(0, "Facts", "started"), (0, "Facts", "succeeded"),
                                      (1, "Print", "started"), (1, "Print", "succeeded")])
        # The background heartbeat ran (heartbeat_seconds 5, the build takes longer).
        self.assertTrue([e for e in events if e["type"] == "heartbeat"])
        # No secret ever left the runner, and the state folder is gone.
        for entry in self.requests():
            self.assertNotIn(SECRET, entry["raw"])
            self.assertNotIn("ghs_testtoken", entry["raw"])
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "state")))

    def assert_every_value_masked(self, stdout):
        """Every build variable dPanel marks to mask, or does not mark, is
        registered with ::add-mask:: (each line of 4 characters or more)
        before the first step runs; the ones it marks false are not."""
        lines = stdout.splitlines()
        first_step = next(i for i, line in enumerate(lines) if line.startswith("::group::"))
        masks = {line[len("::add-mask::"):] for line in lines[:first_step] if line.startswith("::add-mask::")}
        expected, readable = set(), set()
        for variable in self.claim([])["variables"]:
            target = readable if variable.get(MASK_FLAG, True) is False else expected
            target.update(line for line in variable["value"].split("\n") if len(line) >= 4)
        self.assertTrue(expected and readable)
        self.assertLessEqual(expected, masks, f"not masked: {sorted(expected - masks)}")
        self.assertFalse(readable & masks, f"masked although marked false: {sorted(readable & masks)}")
        # Both lines of a multi-line value; no flag and a non-boolean flag mask.
        self.assertIn("-----BEGIN TEST KEY-----", masks)
        self.assertIn("bXVsdGktbGluZS1zZWNyZXQ=", masks)
        self.assertIn("hello", masks)
        self.assertIn("odd-flag-value", masks)
        # dPanel's public platform facts stay readable.
        self.assertNotIn(ARCH, masks)
        self.assertNotIn("github_actions", masks)
        # Too short to mask: masking "0" would blank every 0 in the log.
        self.assertNotIn("0", masks)
        # Readable values are really readable in the log.
        self.assertIn(f"/{ARCH}/glibc/", stdout)

    def assert_tokens_masked(self, stderr):
        """Every OIDC token the action fetched is registered with ::add-mask::."""
        self.assertRegex(stderr, r"::add-mask::test-oidc-token-\d+")

    def test_every_value_is_masked_before_any_step(self):
        port = self.start(self.claim([{"name": "Build", "commands": ["true"]}]))
        prepared = self.run_script("prepare", self.env(port))
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assert_every_value_masked(prepared.stdout)
        self.assert_tokens_masked(prepared.stderr)
        self.assertIn("::add-mask::ghs_testtoken0123456789", prepared.stdout)

    def test_failed_step_reports_masked_tail(self):
        steps = [{"name": "Install", "commands": ["true"]},
                 {"name": "Compile", "commands": ['for i in $(seq 1 80); do echo "line $i"; done; '
                                                  'echo "token=$API_KEY"; exit 3', "echo never"]}]
        port = self.start(self.claim(steps))
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn('Build step "Compile" failed (exit code 3)', prepared.stdout)
        reported = self.run_script("report", {**env})
        self.assertNotEqual(reported.returncode, 0)
        result = self.requests("/result")[0]["body"]
        self.assertEqual(result["status"], "failed")
        failure = result["failure"]
        self.assertEqual((failure["step_index"], failure["step_name"], failure["exit_code"]), (1, "Compile", 3))
        lines = failure["log_tail"].split("\n")
        self.assertEqual(len(lines), 50)
        self.assertEqual(lines[-1], "token=***")
        self.assertNotIn(SECRET, json.dumps(self.requests()))
        events = [r["body"] for r in self.requests("/events") if r["body"]["type"] == "step"]
        self.assertIn({"type": "step", "step_index": 1, "step_name": "Compile", "status": "failed",
                       "at": events[-1]["at"]}, events)

    def test_log_tail_off_when_dpanel_says_so(self):
        port = self.start(self.claim([{"name": "Fail", "commands": ["echo boom; exit 1"]}], report_log_tail=False))
        env = self.env(port)
        self.run_script("prepare", env)
        self.run_script("report", {**env})
        failure = self.requests("/result")[0]["body"]["failure"]
        self.assertNotIn("log_tail", failure)

    def test_claim_refused(self):
        port = self.start(self.claim([]), claim_error={"code": 403, "reason": "run_not_allowed",
                                                       "error": "This run may not claim the build."})
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn("dPanel refused the build (HTTP 403): This run may not claim the build. (run_not_allowed)",
                      prepared.stdout)
        reported = self.run_script("report", env)
        self.assertEqual(reported.returncode, 0)
        self.assertEqual([r["path"] for r in self.requests()], ["/api/v2/builds/claim"])

    def test_native_build_refuses_another_architecture(self):
        claim = self.claim([{"name": "Build", "commands": ["true"]}], target={"arch": OTHER_ARCH})
        claim["manifest"]["target"]["arch"] = OTHER_ARCH
        port = self.start(claim)
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn(f"but the build targets {OTHER_ARCH}", prepared.stdout)
        self.run_script("report", {**env})
        failure = self.requests("/result")[0]["body"]["failure"]
        self.assertEqual((failure["step_index"], failure["step_name"], failure["code"]), (-1, "setup", "setup_failed"))
        self.assertIn(f"but the build targets {OTHER_ARCH}", failure["message"])

    def test_stopped_build_ends_cleanly_without_upload(self):
        # 409 build_not_active (cancelled, timed out, superseded): stop at
        # once, upload nothing, report nothing, and do not fail the job.
        port = self.start(self.claim([{"name": "Build", "commands": ["true"]}]), cancel_events=True)
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assertIn("::notice::dPanel stopped this build", prepared.stdout)
        self.assertEqual(self.outputs().get("stopped"), "true")
        self.assertNotIn("archive-path", self.outputs())
        reported = self.run_script("report", {**env})
        self.assertEqual(reported.returncode, 0, reported.stdout + reported.stderr)
        self.assertEqual(self.requests("/result"), [])

    def test_result_for_a_superseded_build_ends_cleanly(self):
        port = self.start(self.claim([]), result_error={"code": 409, "reason": "build_not_active"})
        env = self.env(port)
        self.assertEqual(self.run_script("prepare", env).returncode, 0)
        reported = self.run_script("report", env)
        self.assertEqual(reported.returncode, 0, reported.stdout + reported.stderr)
        self.assertIn("::notice::dPanel stopped this build before its result", reported.stdout)
        self.assertEqual(self.outputs().get("status"), "stopped")

    def test_claim_retries_503_and_429(self):
        # A claim that answered 503 bound nothing; 429 comes with Retry-After.
        port = self.start(self.claim([]), claim_first=[
            {"code": 503, "reason": "unavailable"},
            {"code": 429, "reason": "rate_limited", "retry_after": 1}])
        env = self.env(port, DPANEL_RETRY_SECONDS="60")
        prepared = self.run_script("prepare", env)
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assertEqual(len(self.requests("/claim")), 3)

    def test_runtime_without_mise_gets_its_os_packages(self):
        claim = self.claim([{"name": "Build", "commands": ["file --version > file-version.txt"]}],
                           runtimes=[{"name": "docker", "tool": "", "version": "27.5.1", "plugin": None,
                                      "os_packages": {"manager": "apt", "packages": ["file"]}, "settings": {},
                                      "path": "", "install_path": ""}],
                           mise=None)
        port = self.start(claim)
        prepared, archive = self.prepare_and_keep_archive(self.env(port))
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assertIn("runtime docker is not installed with mise", prepared.stdout)
        with tarfile.open(archive) as tar:
            self.assertTrue(tar.extractfile("./app/file-version.txt").read().startswith(b"file-"))

    def test_runtime_refusals_before_any_build(self):
        node = {"name": "nodejs", "tool": "node", "version": "22.23.4", "plugin": None,
                "os_packages": {"manager": "apt", "packages": []}, "settings": {},
                "path": "/opt/dpanel/runtimes/nodejs/22.23.4",
                "install_path": "/usr/local/share/mise/installs/node/22.23.4"}
        mise = {"version": "2026.11.6", "sha256": {"amd64": "a" * 64, "arm64": "b" * 64}, "env": {"MISE_YES": "1"},
                "installs_dir": "/usr/local/share/mise/installs", "runtime_root": "/opt/dpanel/runtimes"}
        cases = [
            ({**node, "settings": {"global_packages": ["pnpm"], "prefix": "/opt/x"}}, mise,
             "runtime settings this action does not know (nodejs.prefix)"),
            (node, None, "declares runtimes but no valid mise"),
            ({**node, "os_packages": {"manager": "dnf", "packages": ["gcc"]}}, mise, "A runtime in dPanel's build is not valid"),
            ({**node, "plugin": {"url": "http://example.com/p", "ref": "main"}}, mise, "A runtime in dPanel's build is not valid"),
            ({**node, "settings": {"components": "rustfmt"}}, mise, "A runtime setting in dPanel's build is not valid"),
            ({**node, "path": "/home/alice/node"}, mise, "no valid runtime paths"),
            ({**node, "install_path": "/opt/dpanel/runtimes/../../etc"}, mise, "no valid runtime paths"),
            ({**node, "path": ""}, mise, "no valid runtime paths"),
        ]
        for runtime, mise_value, message in cases:
            with self.subTest(message=message):
                if self.server:
                    self.server.shutdown()
                    self.server.server_close()
                port = self.start(self.claim([{"name": "Build", "commands": ["true"]}], runtimes=[runtime], mise=mise_value))
                prepared = self.run_script("prepare", self.env(port))
                self.assertNotEqual(prepared.returncode, 0)
                self.assertIn(message, prepared.stdout)
                self.assertNotIn("checked out", prepared.stdout)

    def test_links_into_a_declared_runtime_are_kept(self):
        # Runtime path rule: a link leaving the application folder is kept
        # only when it points into a declared runtime's path or install_path
        # and the target exists there (a virtualenv's interpreter, say).
        runtime = {"name": "docs", "tool": "", "version": "1", "plugin": None,
                   "os_packages": {"manager": "apt", "packages": ["file"]}, "settings": {},
                   "path": "/usr/share/doc/file", "install_path": ""}
        build = [{"name": "Links", "commands": [
            "ln -s /usr/share/doc/file/copyright absolute-into-runtime",
            "ln -s ../../../../../usr/share/doc/file/copyright relative-into-runtime"]}]
        port = self.start(self.claim(build, runtimes=[runtime], mise=None))
        prepared, archive = self.prepare_and_keep_archive(self.env(port))
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        with tarfile.open(archive) as tar:
            self.assertEqual(tar.getmember("./app/absolute-into-runtime").linkname, "/usr/share/doc/file/copyright")
            self.assertTrue(tar.getmember("./app/relative-into-runtime").issym())
        # Anywhere else, or a target that does not exist, is refused.
        for command, shown in [("ln -s /usr/share/doc/git/copyright other", "to /usr/share/doc/git/copyright"),
                               ("ln -s /usr/share/doc/file/missing gone", "to /usr/share/doc/file/missing"),
                               ("ln -s /usr/share/doc/filex/copyright prefix", "to /usr/share/doc/filex/copyright")]:
            with self.subTest(command=command):
                self.server.shutdown()
                self.server.server_close()
                port = self.start(self.claim([{"name": "Links", "commands": [command]}], runtimes=[runtime], mise=None))
                prepared = self.run_script("prepare", self.env(port))
                self.assertNotEqual(prepared.returncode, 0)
                self.assertIn("points outside the application folder (" + shown, prepared.stdout)

    def test_link_leaving_the_application_is_refused(self):
        port = self.start(self.claim([{"name": "Build", "commands": ["ln -s /etc/passwd leak"]}]))
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn("points outside the application folder", prepared.stdout)
        self.run_script("report", {**env})
        failure = self.requests("/result")[0]["body"]["failure"]
        self.assertEqual((failure["step_index"], failure["step_name"], failure["code"]), (-1, "pack", "pack_failed"))
        self.assertIn("points outside the application folder", failure["message"])

    def test_upload_failure_is_reported_with_its_code(self):
        # 422: an asset of that name exists (another run uploaded it).
        port = self.start(self.claim([]), upload_code=422)
        env = self.env(port)
        prepared = self.run_script("prepare", env)
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn("release_asset_upload_failed", prepared.stdout)
        self.assertIn("HTTP 422", prepared.stdout)
        self.assertEqual(self.outputs().get("error-code"), "release_asset_upload_failed")
        reported = self.run_script("report", env)
        self.assertNotEqual(reported.returncode, 0)
        failure = self.requests("/result")[0]["body"]["failure"]
        self.assertEqual((failure["step_index"], failure["step_name"]), (-1, "upload"))
        self.assertEqual(failure["code"], "release_asset_upload_failed")
        self.assertIn("HTTP 422", failure["message"])
        self.assertLessEqual(len(failure["message"]), 300)
        self.assertEqual(len(self.entries("upload")), 1)

    def test_upload_retries_and_checks_what_github_stored(self):
        port = self.start(self.claim([]), upload_first=[503, 503])
        prepared = self.run_script("prepare", self.env(port, DPANEL_RETRY_SECONDS="60"))
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        self.assertEqual(len(self.entries("upload")), 3)
        # GitHub stored another digest than the archive's: refused.
        self.server.shutdown()
        self.server.server_close()
        os.remove(self.record)
        port = self.start(self.claim([]), upload_digest="wrong")
        prepared = self.run_script("prepare", self.env(port))
        self.assertNotEqual(prepared.returncode, 0)
        self.assertIn("release_asset_mismatch", prepared.stdout)

    def test_output_anywhere_else_is_refused_before_building(self):
        url = "http://127.0.0.1:{PORT}/repos/%s/releases/%s/assets?name=%s"
        cases = [
            ({"upload_url": url % ("other/repo", "214365870", ASSET_NAME)}, "is not the draft release"),
            ({"upload_url": url % ("acme/shop", "111", ASSET_NAME)}, "is not the draft release"),
            ({"upload_url": url % ("acme/shop", "214365870", "other.tar.gz")}, "is not the draft release"),
            ({"upload_url": "https://uploads.example.com/repos/acme/shop/releases/214365870/assets?name=" + ASSET_NAME},
             "is not the draft release"),
            ({"provider": "s3"}, "output provider"),
            ({"container_name": "v1.2.3"}, "output (draft release"),
        ]
        for change, message in cases:
            with self.subTest(change=change):
                if self.server:
                    self.server.shutdown()
                    self.server.server_close()
                claim = self.claim([{"name": "Build", "commands": ["true"]}])
                claim["output"].update(change)
                port = self.start(claim)
                prepared = self.run_script("prepare", self.env(port))
                self.assertNotEqual(prepared.returncode, 0)
                self.assertIn(message, prepared.stdout)
                self.assertNotIn("checked out", prepared.stdout)
        self.assertEqual(self.entries("upload"), [])
        self.assertEqual(self.entries("github_other"), [])

    def test_inputs_are_checked_before_any_call(self):
        port = self.start(self.claim([]))
        cases = [
            ({"DPANEL_BUILD_NONCE": "short"}, "nonce input"),
            ({"DPANEL_BUILD_ID": "rb_../../x"}, "build input"),
            ({"DPANEL_BUILD_COMMIT": "main"}, "full 40-character"),
            ({"DPANEL_URL": "http://dpanel.example.com"}, "https://"),
        ]
        for extra, message in cases:
            with self.subTest(extra=extra):
                prepared = self.run_script("prepare", self.env(port, **extra))
                self.assertNotEqual(prepared.returncode, 0)
                self.assertIn(message, prepared.stdout)
        self.assertEqual(self.requests(), [])


if __name__ == "__main__":
    unittest.main()
