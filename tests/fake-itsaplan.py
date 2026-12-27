#!/usr/bin/env python3
"""Hermetic fake itsaplan REST API for tests/test_request_domain.sh (no network).

Implements just the routes scripts/request-domain and scripts/approve-domain-ticket.sh
use, with in-memory state, so the CLI + approve flow can be tested without Docker,
without the live itsaplan, and without touching real tickets:

  GET   /projects/<KEY>                     project scaffold (columns + issueTypes)
  GET   /projects/<KEY>/issues/search       text search over title/description
  GET   /projects/<KEY>/issues/<N>          issue by sequence number
  POST  /projects/<KEY>/issues              create issue (201)
  POST  /issues/<N>/comments                add comment (201)
  PATCH /issues/<N>                         update issue (columnId move)

Every request appends one line to --request-log ("METHOD /path?query" plus a
compact JSON body for non-GET methods) so tests can assert what the client did
(and did not) call. Every response requires a non-empty x-api-key header that
is NOT "Bearer "-prefixed (401 otherwise): the real API expects the bare key,
so an unstripped prefix must fail here — mirroring the real auth boundary and
letting tests prove the clients strip the prefix themselves.

Usage:
  fake-itsaplan.py --port-file <path> --request-log <path> [--issues-file <path>]

Binds 127.0.0.1 on an ephemeral port, writes the chosen port to --port-file,
and serves until killed (SIGTERM/SIGINT). Stdlib only.
"""

from __future__ import annotations

import argparse
import json
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PROJECT_KEY_RE = re.compile(r"^[A-Z][A-Z0-9]{0,9}$")

# Mirrors the live ORCASBX scaffold (ids chosen to match the real project so
# tests exercise realistic values; the clients must still resolve them at
# runtime, never hardcode).
PROJECT = {
    "project": {"id": 3, "key": "ORCASBX", "name": "ORCASBX"},
    "columns": [
        {"id": 12, "name": "Backlog", "stateType": "backlog"},
        {"id": 13, "name": "Todo", "stateType": "unstarted"},
        {"id": 14, "name": "In Progress", "stateType": "started"},
        {"id": 17, "name": "In Review", "stateType": "started"},
        {"id": 15, "name": "Done", "stateType": "completed"},
        {"id": 16, "name": "Canceled", "stateType": "canceled"},
    ],
    "issueTypes": [
        {"id": 7, "name": "Feature"},
        {"id": 8, "name": "Bug"},
        {"id": 9, "name": "Task"},
        {"id": 10, "name": "Tech debt"},
        {"id": 11, "name": "Research"},
    ],
    "labels": [],
    "labelGroups": [],
    "assignees": [],
    "customFields": [],
    "issueTemplates": [],
    "sharingEnabled": False,
    "viewer": {"role": "god", "teamRole": None, "via": "api-key"},
    "permissions": [],
}


class State:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.issues: list[dict] = []
        self.comments: list[dict] = []
        self.next_issue_id = 1
        self.next_comment_id = 1

    def create_issue(self, project_key: str, body: dict) -> dict:
        with self.lock:
            issue = {
                "id": self.next_issue_id,
                "projectId": 3,
                "sequenceNumber": self.next_issue_id,
                "identifier": f"{project_key}-{self.next_issue_id}",
                "typeId": body.get("typeId"),
                "assigneeUserId": None,
                "delegateUserId": None,
                "columnId": body.get("columnId"),
                "parentId": None,
                "title": body.get("title", ""),
                "description": body.get("description", ""),
                "priority": body.get("priority"),
                "labelIds": body.get("labelIds", []),
                "archived": False,
                "createdAt": "2026-01-01T00:00:00.000Z",
                "updatedAt": "2026-01-01T00:00:00.000Z",
            }
            self.next_issue_id += 1
            self.issues.append(issue)
            return issue

    def find_by_number(self, project_key: str, seq: int) -> dict | None:
        with self.lock:
            for issue in self.issues:
                if issue["identifier"] == f"{project_key}-{seq}":
                    return issue
            return None

    def search(self, project_key: str, q: str, limit: int) -> list[dict]:
        q_lc = q.lower()
        with self.lock:
            hits = [
                issue
                for issue in self.issues
                if q_lc in issue["title"].lower() or q_lc in issue["description"].lower()
            ]
            return hits[:limit]

    def add_comment(self, issue_id: int, body: dict) -> dict:
        with self.lock:
            comment = {
                "id": self.next_comment_id,
                "issueId": issue_id,
                "body": body.get("body", ""),
            }
            self.next_comment_id += 1
            self.comments.append(comment)
            return comment

    def patch_issue(self, issue_id: int, body: dict) -> dict | None:
        with self.lock:
            for issue in self.issues:
                if issue["id"] == issue_id:
                    for key in ("columnId", "title", "description", "typeId", "priority"):
                        if key in body:
                            issue[key] = body[key]
                    issue["updatedAt"] = "2026-01-02T00:00:00.000Z"
                    return issue
            return None


STATE = State()
LOG_LOCK = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    request_log: str | None = None
    issues_file: str | None = None

    def log_message(self, fmt, *args):  # silence stderr request logging
        pass

    def _log(self, method: str, body: bytes | None) -> None:
        if not self.request_log:
            return
        path = self.path
        line = f"{method} {path}"
        if body and method != "GET":
            try:
                line += " " + json.dumps(json.loads(body), separators=(",", ":"), sort_keys=True)
            except (json.JSONDecodeError, ValueError):
                line += " <unparseable-body>"
        with LOG_LOCK:
            with open(self.request_log, "a", encoding="utf-8") as fh:
                fh.write(line + "\n")

    def _respond(self, status: int, payload) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_body(self) -> bytes | None:
        length = self.headers.get("Content-Length")
        if not length:
            return None
        return self.rfile.read(int(length))

    def _authorized(self) -> bool:
        key = (self.headers.get("x-api-key") or "").strip()
        if not key:
            return False
        # The real API expects a bare key; an Authorization-style "Bearer "
        # prefix must be stripped by the client, so reject it here.
        return not re.match(r"^bearer\s", key, re.IGNORECASE)

    def _unauthorized(self) -> None:
        self._respond(401, {"error": "Authentication required"})

    def do_GET(self):  # noqa: N802
        body = self._read_body()
        self._log("GET", body)
        if not self._authorized():
            return self._unauthorized()
        parsed = urlparse(self.path)
        path = parsed.path
        m = re.match(r"^/projects/([A-Z][A-Z0-9]{0,9})$", path)
        if m:
            return self._respond(200, PROJECT)
        m = re.match(r"^/projects/([A-Z][A-Z0-9]{0,9})/issues/search$", path)
        if m:
            params = parse_qs(parsed.query)
            q = (params.get("q") or [""])[0]
            try:
                limit = int((params.get("limit") or ["50"])[0])
            except ValueError:
                limit = 50
            limit = min(max(limit, 1), 500)
            return self._respond(200, STATE.search(m.group(1), q, limit))
        m = re.match(r"^/projects/([A-Z][A-Z0-9]{0,9})/issues/([0-9]+)$", path)
        if m:
            issue = STATE.find_by_number(m.group(1), int(m.group(2)))
            if issue is None:
                return self._respond(404, {"error": "Issue not found"})
            return self._respond(200, issue)
        return self._respond(404, {"error": "Not found"})

    def do_POST(self):  # noqa: N802
        body = self._read_body()
        self._log("POST", body)
        if not self._authorized():
            return self._unauthorized()
        parsed = urlparse(self.path)
        path = parsed.path
        m = re.match(r"^/projects/([A-Z][A-Z0-9]{0,9})/issues$", path)
        if m:
            try:
                payload = json.loads(body or b"{}")
            except (json.JSONDecodeError, ValueError):
                return self._respond(400, {"error": "Invalid JSON body"})
            if not isinstance(payload, dict) or not payload.get("title") or payload.get("columnId") is None:
                return self._respond(400, {"error": "title and columnId are required"})
            issue = STATE.create_issue(m.group(1), payload)
            if self.issues_file:
                with LOG_LOCK:
                    with open(self.issues_file, "a", encoding="utf-8") as fh:
                        fh.write(json.dumps(issue, separators=(",", ":")) + "\n")
            return self._respond(201, issue)
        m = re.match(r"^/issues/([0-9]+)/comments$", path)
        if m:
            try:
                payload = json.loads(body or b"{}")
            except (json.JSONDecodeError, ValueError):
                return self._respond(400, {"error": "Invalid JSON body"})
            if not isinstance(payload, dict) or not payload.get("body"):
                return self._respond(400, {"error": "body is required"})
            comment = STATE.add_comment(int(m.group(1)), payload)
            return self._respond(201, comment)
        return self._respond(404, {"error": "Not found"})

    def do_PATCH(self):  # noqa: N802
        body = self._read_body()
        self._log("PATCH", body)
        if not self._authorized():
            return self._unauthorized()
        parsed = urlparse(self.path)
        m = re.match(r"^/issues/([0-9]+)$", parsed.path)
        if m:
            try:
                payload = json.loads(body or b"{}")
            except (json.JSONDecodeError, ValueError):
                return self._respond(400, {"error": "Invalid JSON body"})
            issue = STATE.patch_issue(int(m.group(1)), payload if isinstance(payload, dict) else {})
            if issue is None:
                return self._respond(404, {"error": "Issue not found"})
            return self._respond(200, issue)
        return self._respond(404, {"error": "Not found"})


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--request-log", required=True)
    parser.add_argument("--issues-file", default=None)
    args = parser.parse_args()

    Handler.request_log = args.request_log
    Handler.issues_file = args.issues_file

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(args.port_file, "w", encoding="utf-8") as fh:
        fh.write(str(server.server_address[1]))
        fh.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())