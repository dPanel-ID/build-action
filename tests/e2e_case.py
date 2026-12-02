#!/usr/bin/env python3
"""Writes the mock dPanel's case for one self-test build: the claim answer
dPanel would send for the example in tests/examples/<case>.

  e2e_case.py <case> <commit> <out.json> <release ID> <owner/repo>

The release is the draft release the self-test job created for this build;
the claim's output points at it, as dPanel's would.

The definitions below are test cases only (see tests/examples/README.md);
the action knows nothing about them.
"""

import json
import platform
import sys

BUILD_ID = "rb_selftest000000000001"
NONCE = "c0ffee" * 10 + "abcd"
ARCH = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]

MISE = {
    "version": "2026.11.6",
    "sha256": {"amd64": "5fb74f80aab81e0a5ca20eb6414cc69b78ae0cab1deaeb521572ed26d8d4a6e3",
               "arm64": "85dc0c3514151f8c950745f9cafaec424dd7f13f379108fb60adb1402394a3c1"},
    "env": {"MISE_EXPERIMENTAL": "1", "MISE_YES": "1", "PHP_DPANEL_PREBUILT_ONLY": "1"},
    "installs_dir": "/usr/local/share/mise/installs",
    "runtime_root": "/opt/dpanel/runtimes",
}


def runtime(name, tool, version, plugin=None, packages=(), settings=None, line=None):
    """One runtimes[] entry, as dPanel sends it (contract §1.3): at the
    server's own paths (runtime path rule)."""
    return {"name": name, "tool": tool, "version": version, "plugin": plugin,
            "os_packages": {"manager": "apt", "packages": list(packages)}, "settings": settings or {},
            "path": f"{MISE['runtime_root']}/{name}/{line or version}",
            "install_path": f"{MISE['installs_dir']}/{tool}/{version}"}


CASES = {
    "interpreted": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [runtime("nodejs", "node", "22.23.4")],
        "steps": [{"name": "Versions", "commands": ["node --version"]},
                  {"name": "Build", "commands": ["node build.js", "test -s dist/index.html"]}],
    },
    "static": {
        "image": "debian:12", "distro": "debian", "distro_version": "12",
        "runtimes": [runtime("go", "go", "1.23.12")],
        "variables": [{"key": "CGO_ENABLED", "value": "0"}],
        "steps": [{"name": "Build", "commands": ["go build -trimpath -o bin/hello .", "./bin/hello"]}],
    },
    "jvm": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [runtime("java", "java", "temurin-21.0.13+9.0.LTS")],
        "steps": [{"name": "Compile", "commands": ["mkdir -p build/classes", "javac -d build/classes src/Hello.java"]},
                  {"name": "Package", "commands": [
                      "jar --create --file build/hello.jar --main-class Hello -C build/classes .",
                      "java -jar build/hello.jar"]}],
    },
    # A mise plugin, mise's environment, global packages, a toolchain with its
    # own store, profile and components, and OS packages, all from dPanel.
    "runtimes": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [
            runtime("php", "php", "8.4.27", line="8.4",
                    plugin={"url": "https://github.com/dPanel-ID/mise-php",
                            "ref": "e0c7455217b10c0d87b555e1fb0bbcb431680d08"}),
            runtime("nodejs", "node", "22.23.4", settings={"global_packages": ["pnpm"]}),
            runtime("rust", "rust", "1.91.0", packages=["build-essential", "pkg-config", "libssl-dev"],
                    settings={"home": "/usr/local/share/mise/rust", "profile": "minimal",
                              "components": ["rustfmt", "clippy"]}),
        ],
        "steps": [{"name": "Versions", "commands": ["php -v", "pnpm --version", "rustc --version",
                                                    "cargo --version", "rustfmt --version"]},
                  {"name": "Build", "commands": ["mkdir -p bin", "rustc -O hello.rs -o bin/hello-rs",
                                                 "./bin/hello-rs"]}],
    },
    # A virtualenv: its interpreter is a link into the Python runtime, kept
    # because the runtime sits at the server's paths.
    "venv": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [runtime("python", "python", "3.12.16")],
        "steps": [{"name": "Virtualenv", "commands": ["python3 -m venv .venv", ".venv/bin/python app.py",
                                                      "ls -l .venv/bin/python*"]}],
    },
}


def main(case, commit, out, release_id, repository):
    spec = CASES[case]
    target = {"os": "linux", "arch": ARCH, "arch_uname": platform.machine(), "libc": "glibc",
              "libc_version": "unknown", "distro": spec["distro"], "distro_version": spec["distro_version"],
              "key": f"linux/{ARCH}/glibc/{spec['distro']}-{spec['distro_version']}"}
    # The application's own variables are masked; dPanel's public platform
    # facts are not (contract §1.3, "mask").
    own = [{"key": "GREETING", "value": "hello from the self-test"}] + spec.get("variables", [])
    facts = [
        {"key": "DPANEL_TARGET_OS", "value": "linux"},
        {"key": "DPANEL_TARGET_ARCH", "value": ARCH},
        {"key": "DPANEL_TARGET_ARCH_UNAME", "value": platform.machine()},
        {"key": "DPANEL_TARGET_LIBC", "value": "glibc"},
        {"key": "DPANEL_TARGET_LIBC_VERSION", "value": "unknown"},
        {"key": "DPANEL_TARGET_DISTRO", "value": spec["distro"]},
        {"key": "DPANEL_TARGET_DISTRO_VERSION", "value": spec["distro_version"]},
        {"key": "DPANEL_BUILD_HOST_ARCH", "value": ARCH},
        {"key": "DPANEL_BUILD_ENVIRONMENT", "value": "github_actions"},
    ]
    variables = [{**v, "mask": True} for v in own] + [{**v, "mask": False} for v in facts]
    asset = f"linux-{ARCH}-glibc-{spec['distro']}-{spec['distro_version']}.tar.gz"
    claim = {
        "build_id": BUILD_ID, "application_id": "9001", "commit": commit, "ref": "refs/heads/main",
        "target": target, "strategy": "native", "image": spec["image"],
        "path": "/home/selftest/apps/example", "user": "selftest", "workdir": f"tests/examples/{case}",
        "steps": spec["steps"], "variables": variables, "runtimes": spec["runtimes"], "mise": MISE,
        "output": {
            "provider": "github_release", "container_id": release_id,
            "container_name": f"dpanel-build-selftest-{case}-{ARCH}", "name": asset,
            "upload_url": f"https://uploads.github.com/repos/{repository}/releases/{release_id}/assets?name={asset}",
            "content_type": "application/gzip", "max_bytes": 1073741824,
        },
        "manifest": {"version": 1, "application_id": "9001", "build_id": BUILD_ID, "commit": commit,
                     "target": {k: target[k] for k in ("os", "arch", "libc", "distro", "distro_version")}},
        "heartbeat_seconds": 30,
        "deadline": "2099-01-01T00:00:00Z",
    }
    with open(out, "w", encoding="utf-8") as handle:
        json.dump({"claim": claim, "nonce": NONCE}, handle, indent=2)
    print(f"BUILD_ID={BUILD_ID}\nNONCE={NONCE}")


if __name__ == "__main__":
    main(*sys.argv[1:6])
