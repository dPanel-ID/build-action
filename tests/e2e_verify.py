#!/usr/bin/env python3
"""Checks one self-test build end to end: what the action reported to the
mock dPanel, and the artifact GitHub stores, exactly as a server would get it.

  e2e_verify.py <case.json> <requests.jsonl> <artifact.zip> <interpreted|static|jvm>

- the result is "succeeded" with the archive's SHA-256 and size;
- the artifact zip holds exactly one file, whose SHA-256 and size match;
- the archive has relative paths only, no .git, dPanel's manifest verbatim;
- every ELF file is 64-bit little-endian for this runner's architecture;
- no variable value reached dPanel.
"""

import hashlib
import io
import json
import platform
import struct
import sys
import tarfile
import zipfile

ELF_MACHINE = {"x86_64": 62, "aarch64": 183}[platform.machine()]
EXPECTED = {
    "interpreted": ["./tests/examples/interpreted/dist/index.html", "./tests/examples/interpreted/dist/build.json"],
    "static": ["./tests/examples/static/bin/hello"],
    "jvm": ["./tests/examples/jvm/build/hello.jar"],
    "runtimes": ["./tests/examples/runtimes/bin/hello-rs"],
}


def main(case_file, record_file, zip_file, case):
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

    with zipfile.ZipFile(zip_file) as archive_zip:
        entries = [i for i in archive_zip.infolist() if not i.is_dir()]
        assert [e.filename for e in entries] == [claim["artifact"]["file"]], entries
        data = archive_zip.read(entries[0])
    assert hashlib.sha256(data).hexdigest() == result["archive"]["sha256"], "SHA-256 differs"
    assert len(data) == result["archive"]["size_bytes"], "size differs"

    elf_files = 0
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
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
          f"sha256 {result['archive']['sha256']}")


if __name__ == "__main__":
    main(*sys.argv[1:5])
