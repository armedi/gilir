#!/usr/bin/env python3
"""Minimal OpenCode V2 mock: just enough of the API for Gilir's bootstrap.

Records every write to a JSON file so the e2e script can assert the exact
number of worktrees, sessions and prompts.
"""
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_PATH = sys.argv[2]
state = {"worktrees": [], "sessions": [], "prompts": [], "forms": [], "permissions": [], "shells": []}


def save():
    with open(STATE_PATH, "w") as handle:
        json.dump(state, handle)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        length = int(self.headers.get("content-length") or 0)
        if not length:
            return {}
        return json.loads(self.rfile.read(length))

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/api/info":
            return self._send(200, {"pid": os.getpid()})
        if path == "/api/session/active":
            data = {s["id"]: {"type": "running"} for s in state["sessions"] if s.get("running")}
            return self._send(200, {"data": data})
        if path.startswith("/api/session/"):
            sid = path[len("/api/session/"):]
            for s in state["sessions"]:
                if s["id"] == sid:
                    return self._send(200, {"data": s})
            return self._send(404, {"_tag": "SessionNotFoundError", "message": "no such session"})
        if path == "/api/location":
            return self._send(200, {"directory": state["directory"], "project": {"id": "prj_mock"}})
        if path == "/api/worktree":
            return self._send(200, state["worktrees"])
        if path.startswith("/api/form"):
            return self._send(200, {"data": state["forms"]})
        if path.startswith("/api/permission"):
            return self._send(200, {"data": state["permissions"]})
        if path.startswith("/api/shell"):
            return self._send(200, {"data": state["shells"]})
        return self._send(404, {"_tag": "RouteNotFound", "message": "no such route"})

    def do_POST(self):
        path = self.path.split("?")[0]
        body = self._body()
        if path == "/api/worktree":
            worktree = {"directory": "/tmp/mock/" + body.get("name", "wt"), "strategy": "worktree"}
            state["worktrees"].append(worktree)
            save()
            return self._send(200, worktree)
        if path == "/api/session":
            now = int(time.time() * 1000)
            session = {
                "id": body.get("id"),
                # V2 nests the working directory under `location` and requires a
                # creation/update time; a session without them is unreadable.
                "location": {"directory": (body.get("location") or {}).get("directory", "")},
                "parentID": None,
                "running": True,
                "time": {"created": now, "updated": now, "idle": None},
                "outcome": None,
            }
            state["sessions"].append(session)
            save()
            return self._send(200, {"data": session})
        if path.endswith("/prompt"):
            sid = path.split("/")[3]
            state["prompts"].append({"sessionID": sid, "id": body.get("id"), "text": body.get("text")})
            save()
            return self._send(200, {"data": {"id": body.get("id"), "sessionID": sid, "type": "user"}})
        # Test controls. A real OpenCode server changes session state as its
        # agent works; the mock needs an explicit switch for the same events.
        if path.startswith("/mock/session/"):
            sid = path[len("/mock/session/"):]
            for session in state["sessions"]:
                if session["id"] != sid:
                    continue
                if "running" in body:
                    session["running"] = bool(body["running"])
                if "outcome" in body:
                    session["outcome"] = body["outcome"]
                if "idle" in body:
                    session["time"]["idle"] = body["idle"]
                if body.get("forget"):
                    state["sessions"].remove(session)
                save()
                return self._send(200, {"data": session})
            return self._send(404, {"_tag": "SessionNotFoundError", "message": "no such session"})
        if path == "/mock/form":
            state["forms"].append({
                "id": body.get("id", "frm_mock"),
                "sessionID": body.get("sessionID"),
                "title": body.get("title", ""),
            })
            save()
            return self._send(200, {"data": state["forms"]})
        return self._send(404, {"_tag": "RouteNotFound", "message": "no such route"})


if __name__ == "__main__":
    state["directory"] = os.environ.get("MOCK_DIRECTORY", "/tmp")
    save()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
