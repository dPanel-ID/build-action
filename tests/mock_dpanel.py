#!/usr/bin/env python3
"""A mock of dPanel's runner API for the build action's tests.

It answers the three runner calls of the API contract
(docs/applications/github-actions-build-api.md in the dPanel backend):

  POST /api/v2/builds/claim
  POST /api/v2/builds/{id}/events
  POST /api/v2/builds/{id}/result

and, for tests that run outside GitHub Actions, a fake OIDC token endpoint
(GET /oidc?audience=...) standing in for ACTIONS_ID_TOKEN_REQUEST_URL, and
GitHub's release asset upload (POST /repos/{owner}/{repo}/releases/{id}/assets
?name=...). Any other GitHub path answers 404 and is recorded, so a test can
check the action touched nothing else.

Every request is appended to a JSON-lines record file, so a test can check
what the action sent. The mock checks the request shapes of the contract and
answers 400 when they are wrong. Standard library only.

  mock_dpanel.py --port 8765 --case case.json --record requests.jsonl [--any-token]
"""

import argparse
import hashlib
import json
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

OIDC_REQUEST_TOKEN = "test-request-token"
OIDC_PREFIX = "test-oidc-token-"
CLAIM_KEYS = {"build_id", "nonce", "workflow_version", "action_version", "runner"}
EVENT_TYPES = {"heartbeat", "step", "phase"}
PHASES = {"checkout", "setup", "build", "pack", "upload"}
STEP_STATUSES = {"started", "succeeded", "failed"}


class Mock:
    """State shared by the handler threads.

    case keys: claim (the claim answer's data), nonce, claim_error
    ({"code", "reason", "error"}), claim_first (answers given, in order, to
    the first claims: {"code", "reason", "retry_after"}), cancel_events
    (bool), result_error ({"code", "reason"}); for the upload: upload_first
    (statuses answered, in order, to the first uploads), upload_code (then,
    default 201), upload_digest ("wrong" to answer another digest).
    """

    def __init__(self, case, record, any_token=False):
        self.case = case
        self.record = record
        self.any_token = any_token
        self.lock = threading.Lock()
        self.tokens = 0

    def log(self, entry):
        with self.lock:
            with open(self.record, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry) + "\n")

    def new_token(self):
        with self.lock:
            self.tokens += 1
            return f"{OIDC_PREFIX}{self.tokens}"


def make_handler(mock):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):  # quiet
            pass

        def answer(self, code, body):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def fail(self, code, reason, error, retry_after=None):
            body = {"code": code, "status": "failed", "error": error, "reason": reason}
            if code == 409 and reason == "build_not_active":
                body["data"] = {"cancel": True}
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            if retry_after is not None:
                self.send_header("Retry-After", str(retry_after))
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            url = urlsplit(self.path)
            if url.path.startswith("/repos/"):
                return self.do_GET_github(url)
            if url.path != "/oidc":
                return self.fail(404, "not_found", "Not found.")
            audience = parse_qs(url.query).get("audience", [""])[0]
            auth = self.headers.get("Authorization", "")
            mock.log({"kind": "oidc", "audience": audience, "auth_ok": auth == f"Bearer {OIDC_REQUEST_TOKEN}"})
            if auth != f"Bearer {OIDC_REQUEST_TOKEN}" or audience != "dpanel-build":
                return self.fail(401, "token_invalid", "Bad OIDC request.")
            self.answer(200, {"value": mock.new_token()})

        def do_POST(self):
            url = urlsplit(self.path)
            if url.path.startswith("/repos/"):
                return self.upload(url)
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            auth = self.headers.get("Authorization", "")
            token_ok = auth.startswith("Bearer ") and (
                mock.any_token and len(auth) > 20 or auth.startswith(f"Bearer {OIDC_PREFIX}"))
            try:
                body = json.loads(raw or b"null")
            except ValueError:
                body = None
            mock.log({"kind": "api", "path": url.path, "auth_ok": token_ok,
                      "content_type": self.headers.get("Content-Type", ""), "body": body,
                      "raw": raw.decode("utf-8", "replace")})
            if not token_ok:
                return self.fail(401, "token_invalid", "The OIDC token is not valid.")
            if self.headers.get("Content-Type") != "application/json" or not isinstance(body, dict):
                return self.fail(400, "bad_request", "The body must be a JSON object.")
            case = mock.case
            claim = case["claim"]
            build_id = claim["build_id"]
            if url.path == "/api/v2/builds/claim":
                return self.claim(body, case)
            match = re.fullmatch(r"/api/v2/builds/([^/]+)/(events|result)", url.path)
            if not match or match.group(1) != build_id:
                return self.fail(404, "build_not_found", "No such build.")
            if match.group(2) == "events":
                return self.event(body, case, build_id)
            return self.result(body, case, build_id)

        def upload(self, url):
            """GitHub's release asset upload, as uploads.github.com answers it."""
            length = int(self.headers.get("Content-Length") or 0)
            data = self.rfile.read(length) if length else b""
            name = parse_qs(url.query).get("name", [""])[0]
            entry = {"kind": "upload", "path": url.path, "name": name,
                     "auth": self.headers.get("Authorization", ""),
                     "content_type": self.headers.get("Content-Type", ""),
                     "content_length": length, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
            mock.log(entry)
            case = mock.case
            output = case["claim"]["output"]
            expected = f"/repos/acme/shop/releases/{output['container_id']}/assets"
            if url.path != expected or name != output["name"]:
                return self.fail(404, "not_found", "Not Found")
            with mock.lock:
                first = case.get("upload_first") or []
                code = first.pop(0) if first else case.get("upload_code", 201)
            if code != 201:
                messages = {422: "Validation Failed", 503: "Service Unavailable", 403: "Resource not accessible by integration"}
                return self.answer(code, {"message": messages.get(code, "Error")})
            digest = "sha256:" + ("0" * 64 if case.get("upload_digest") == "wrong" else entry["sha256"])
            self.answer(201, {"id": 98765432, "name": name, "state": "uploaded", "size": len(data),
                              "digest": digest, "content_type": entry["content_type"],
                              "uploader": {"login": "github-actions[bot]"}})

        def do_GET_github(self, url):
            mock.log({"kind": "github_other", "method": "GET", "path": url.path})
            return self.fail(404, "not_found", "Not Found")

        def do_PATCH(self):
            mock.log({"kind": "github_other", "method": "PATCH", "path": self.path})
            return self.fail(404, "not_found", "Not Found")

        def do_DELETE(self):
            mock.log({"kind": "github_other", "method": "DELETE", "path": self.path})
            return self.fail(404, "not_found", "Not Found")

        def claim(self, body, case):
            if set(body) != CLAIM_KEYS or not isinstance(body["workflow_version"], int) \
                    or set(body.get("runner") or {}) != {"os", "arch"}:
                return self.fail(400, "bad_request", "The claim body does not match the contract.")
            first = case.get("claim_first") or []
            with mock.lock:
                answer = first.pop(0) if first else None
            if answer:
                return self.fail(answer["code"], answer["reason"], "Try again.", answer.get("retry_after"))
            error = case.get("claim_error")
            if error:
                return self.fail(error["code"], error["reason"], error["error"])
            if body["build_id"] != case["claim"]["build_id"]:
                return self.fail(404, "build_not_found", "No such build.")
            if body["nonce"] != case["nonce"]:
                return self.fail(403, "nonce_mismatch", "The nonce does not match the build.")
            self.answer(200, {"code": 200, "status": "success", "data": case["claim"]})

        def event(self, body, case, build_id):
            kind = body.get("type")
            ok = kind in EVENT_TYPES
            if kind == "phase":
                ok = body.get("phase") in PHASES
            elif kind == "step":
                ok = isinstance(body.get("step_index"), int) and isinstance(body.get("step_name"), str) \
                    and len(body["step_name"]) <= 128 and body.get("status") in STEP_STATUSES
            if not ok:
                return self.fail(400, "bad_request", "The event does not match the contract.")
            if case.get("cancel_events"):
                return self.fail(409, "build_not_active", "The build was stopped.")
            self.answer(200, {"code": 200, "status": "success",
                              "data": {"build_id": build_id, "status": "running", "cancel": False}})

        def result(self, body, case, build_id):
            status = body.get("status")
            ok = status in ("succeeded", "failed") and re.fullmatch(r"[0-9a-f]{40}", str(body.get("commit")))
            if status == "succeeded":
                archive, output = body.get("archive") or {}, body.get("output") or {}
                ok = ok and re.fullmatch(r"[0-9a-f]{64}", str(archive.get("sha256"))) \
                    and isinstance(archive.get("size_bytes"), int) and isinstance(output.get("id"), int) \
                    and set(body) == {"status", "commit", "archive", "output"}
            elif status == "failed":
                failure = body.get("failure") or {}
                ok = ok and isinstance(failure.get("step_index"), int) and isinstance(failure.get("step_name"), str) \
                    and len(failure.get("log_tail", "").encode()) <= 8192
                if failure.get("step_index") == -1:
                    # Outside the steps: a code and a message (contract §1.5).
                    ok = ok and re.fullmatch(r"[a-z][a-z0-9_]*", str(failure.get("code"))) \
                        and isinstance(failure.get("message"), str) and 0 < len(failure["message"]) <= 300
            if not ok or len(json.dumps(body)) > 16384:
                return self.fail(400, "bad_request", "The result does not match the contract.")
            error = case.get("result_error")
            if error:
                return self.fail(error["code"], error["reason"], "The result was refused.")
            self.answer(200, {"code": 200, "status": "success", "data": {"build_id": build_id, "status": status}})

    return Handler


def serve(case, record, port=0, any_token=False):
    """Starts the mock in a thread; returns (server, port)."""
    server = ThreadingHTTPServer(("127.0.0.1", port), make_handler(Mock(case, record, any_token)))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, server.server_address[1]


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--case", required=True)
    parser.add_argument("--record", required=True)
    parser.add_argument("--any-token", action="store_true", help="accept any bearer token (real GitHub OIDC)")
    args = parser.parse_args(argv)
    with open(args.case, encoding="utf-8") as handle:
        case = json.load(handle)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(Mock(case, args.record, args.any_token)))
    print(f"mock dPanel on 127.0.0.1:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main(sys.argv[1:])
