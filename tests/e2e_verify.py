#!/usr/bin/env python3
"""Checks one self-test build end to end: what the action reported to the
mock dPanel, and the artifact GitHub stores, exactly as a server would get it.

  e2e_verify.py <case.json> <requests.jsonl> <archive.tar.gz> <case> <asset.json>

- the result is "succeeded" with the archive's SHA-256 and size and the
  asset's ID;
- GitHub's asset (asset.json, from the API) is in the draft release, named
  by the target key, uploaded by github-actions[bot], with that digest and
  size, and the downloaded .tar.gz has them too;
- the archive has relative paths only, no .git, dPanel's manifest verbatim;
- every ELF file is 64-bit little-endian for this runner's architecture;
- no variable value reached dPanel.
"""

import hashlib
import io
import json
import platform
import posixpath
import struct
import sys
import tarfile

ELF_MACHINE = {"x86_64": 62, "aarch64": 183}[platform.machine()]
EXPECTED = {
    "interpreted": ["./tests/examples/interpreted/dist/index.html", "./tests/examples/interpreted/dist/build.json"],
    "static": ["./tests/examples/static/bin/hello"],
    "jvm": ["./tests/examples/jvm/build/hello.jar"],
    "runtimes": ["./tests/examples/runtimes/bin/hello-rs"],
    "venv": ["./tests/examples/venv/.venv/bin/python", "./tests/examples/venv/.venv/pyvenv.cfg"],
}


def main(case_file, record_file, archive_file, case, asset_file):
    with open(case_file) as handle:
        claim = json.load(handle)["claim"]
    with open(record_file) as handle:
        requests = [json.loads(line) for line in handle if line.strip()]
    api = [r for r in requests if r.get("kind") == "api"]
    results = [r["body"] for r in api if r["path"].endswith("/result")]
    assert len(results) == 1, f"expected one result, got {len(results)}"
    result = results[0]
    assert result["status"] == "succeeded", result
    assert all(r["auth_ok"] for r in api), "a call had no OIDC token"
    # Values long enough to mean something ("0" is in every body).
    for value in (v["value"] for v in claim["variables"] if not v["key"].startswith("DPANEL_") and len(v["value"]) >= 8):
        assert all(value not in r["raw"] for r in api), "a build variable value reached dPanel"

    with open(asset_file) as handle:
        asset = json.load(handle)
    assert result["output"]["id"] == asset["id"], (result["output"], asset["id"])
    assert asset["name"] == claim["output"]["name"], asset["name"]
    assert asset["state"] == "uploaded", asset["state"]
    assert asset["uploader"]["login"] == "github-actions[bot]", asset["uploader"]["login"]
    assert asset["digest"] == "sha256:" + result["archive"]["sha256"], (asset.get("digest"), result["archive"])
    assert asset["size"] == result["archive"]["size_bytes"], (asset["size"], result["archive"])
    with open(archive_file, "rb") as handle:
        data = handle.read()
    assert data[:2] == b"\x1f\x8b", "the download is not the .tar.gz itself"
    assert hashlib.sha256(data).hexdigest() == result["archive"]["sha256"], "SHA-256 differs"
    assert len(data) == result["archive"]["size_bytes"], "size differs"

    # Runtime path rule: a link leaving the application folder must point
    # into a declared runtime's path or install_path (the server refuses
    # any other).
    app = claim["path"]
    runtime_paths = [p for r in claim["runtimes"] for p in (r.get("path"), r.get("install_path")) if p]
    runtime_links = 0
    elf_files = 0
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        for member in tar.getmembers():
            if not member.issym():
                continue
            here = posixpath.join(app, posixpath.dirname(member.name[2:]))
            target = posixpath.normpath(member.linkname if member.linkname.startswith("/")
                                        else posixpath.join(here, member.linkname))
            if target == app or target.startswith(app + "/"):
                continue
            assert any(target == p or target.startswith(p + "/") for p in runtime_paths), \
                f"{member.name} links outside the application and the runtimes: {target}"
            runtime_links += 1
    if case == "venv":
        assert runtime_links >= 1, "the virtualenv has no link into the Python runtime"
        names = tar.getnames()
        assert all(n == "." or (n.startswith("./") and "/../" not in n) for n in names), names
        assert not [n for n in names if n == "./.git" or n.startswith("./.git/")], "archive holds .git"
        manifest = json.load(tar.extractfile("./.dpanel-build.json"))
        assert manifest == claim["manifest"], (manifest, claim["manifest"])
        for name in EXPECTED[case]:
            assert name in names, f"missing {name}"
        for member in tar.getmembers():
            if not member.isreg():
                continue
            head = tar.extractfile(member).read(20)
            if head[:4] != b"\x7fELF":
                continue
            machine = struct.unpack_from("<H", head, 18)[0]
            assert head[4] == 2 and head[5] == 1 and machine == ELF_MACHINE, f"{member.name}: ELF machine {machine}"
            elf_files += 1
    if case in ("static", "runtimes"):
        assert elf_files >= 1, f"the {case} case built no ELF file"
    print(f"ok: {case} on {platform.machine()}: {len(names)} entries, {elf_files} ELF files, "
          f"{runtime_links} links into runtimes, "
          f"sha256 {result['archive']['sha256']}")


if __name__ == "__main__":
    main(*sys.argv[1:6])
