#!/usr/bin/env python3
"""Writes the mock dPanel's case for one self-test build: the claim answer
dPanel would send for the example in tests/examples/<case>.

  e2e_case.py <interpreted|static|jvm> <commit> <out.json>

The definitions below are test cases only (see tests/examples/README.md);
the action knows nothing about them.
"""

import json
import platform
import sys

BUILD_ID = "rb_selftest000000000001"
NONCE = "c0ffee" * 10 + "abcd"
ARCH = {"x86_64": "amd64", "aarch64": "arm64"}[platform.machine()]

CASES = {
    "interpreted": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [{"name": "node", "version": "22.23.4"}],
        "steps": [{"name": "Versions", "commands": ["node --version"]},
                  {"name": "Build", "commands": ["node build.js", "test -s dist/index.html"]}],
    },
    "static": {
        "image": "debian:12", "distro": "debian", "distro_version": "12",
        "runtimes": [{"name": "go", "version": "1.23.12"}],
        "variables": [{"key": "CGO_ENABLED", "value": "0"}],
        "steps": [{"name": "Build", "commands": ["go build -trimpath -o bin/hello .", "./bin/hello"]}],
    },
    "jvm": {
        "image": "ubuntu:24.04", "distro": "ubuntu", "distro_version": "24.04",
        "runtimes": [{"name": "java", "version": "temurin-21.0.13+9.0.LTS"}],
        "steps": [{"name": "Compile", "commands": ["mkdir -p build/classes", "javac -d build/classes src/Hello.java"]},
                  {"name": "Package", "commands": [
                      "jar --create --file build/hello.jar --main-class Hello -C build/classes .",
                      "java -jar build/hello.jar"]}],
    },
}


def main(case, commit, out):
    spec = CASES[case]
    target = {"os": "linux", "arch": ARCH, "arch_uname": platform.machine(), "libc": "glibc",
              "libc_version": "unknown", "distro": spec["distro"], "distro_version": spec["distro_version"],
              "key": f"linux/{ARCH}/glibc/{spec['distro']}-{spec['distro_version']}"}
    variables = [{"key": "GREETING", "value": "hello from the self-test"}] + spec.get("variables", []) + [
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
    claim = {
        "build_id": BUILD_ID, "application_id": "9001", "commit": commit, "ref": "refs/heads/main",
        "target": target, "strategy": "native", "image": spec["image"],
        "path": "/home/selftest/apps/example", "user": "selftest", "workdir": f"tests/examples/{case}",
        "steps": spec["steps"], "variables": variables, "runtimes": spec["runtimes"],
        "artifact": {"name": f"dpanel-build-{BUILD_ID}-{case}-{ARCH}", "file": "dpanel-build.tar.gz",
                     "retention_days": 1, "max_bytes": 1073741824},
        "manifest": {"version": 1, "application_id": "9001", "build_id": BUILD_ID, "commit": commit,
                     "target": {k: target[k] for k in ("os", "arch", "libc", "distro", "distro_version")}},
        "heartbeat_seconds": 30,
        "deadline": "2099-01-01T00:00:00Z",
    }
    with open(out, "w", encoding="utf-8") as handle:
        json.dump({"claim": claim, "nonce": NONCE}, handle, indent=2)
    print(f"BUILD_ID={BUILD_ID}\nNONCE={NONCE}")


if __name__ == "__main__":
    main(*sys.argv[1:4])
