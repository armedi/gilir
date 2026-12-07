#!/usr/bin/env python3
"""Minimal OpenCode V2 mock: just enough of the API for Gilir's bootstrap.

Records every write to a JSON file so the e2e script can assert the exact
number of worktrees, sessions and prompts.
"""
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_PATH = sys.argv[2]
state = {"worktrees": [], "sessions": [], "prompts": [], "forms": [], "permissions": [], "shells": [], "inbox": [], "messages": []}


def _location_directory(path):
    query = path.split("?", 1)[1] if "?" in path else ""
    for pair in query.split("&"):
        key, _, value = pair.partition("=")
        if key == "location%5Bdirectory%5D" or key == "location[directory]":
            return __import__("urllib.parse", fromlist=["unquote"]).unquote(value)
    return None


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
        if path.endswith("/inbox") and path.startswith("/api/session/"):
            sid = path[len("/api/session/"):-len("/inbox")]
            return self._send(200, {
                "data": [item for item in state["inbox"] if item["sessionID"] == sid]
            })
        if "/message/" in path and path.startswith("/api/session/"):
            rest = path[len("/api/session/"):]
            sid, mid = rest.split("/message/", 1)
            for message in state["messages"]:
                if message["sessionID"] == sid and message["id"] == mid:
                    return self._send(200, {"data": message})
            return self._send(404, {"error": "MessageNotFound"})
        if path.startswith("/api/session/"):
            sid = path[len("/api/session/"):]
            for s in state["sessions"]:
                if s["id"] == sid:
                    return self._send(200, {"data": s})
            return self._send(404, {"error": "SessionNotFound"})
        if path == "/api/location":
            return self._send(200, {"directory": state["directory"], "project": {"id": "prj_mock"}})
        if path == "/api/worktree":
            return self._send(200, state["worktrees"])
        if path.startswith("/api/form"):
            # Scope by the location query when a form names a directory, the
            # way a real server only lists pending items for that checkout.
            directory = _location_directory(self.path)
            return self._send(200, {
                "data": [f for f in state["forms"]
                         if directory is None or f.get("directory") in (None, directory)]
            })
        if path.startswith("/api/permission"):
            return self._send(200, {"data": state["permissions"]})
        if path.startswith("/api/shell"):
            return self._send(200, {"data": state["shells"]})
        return self._send(404, {"error": "NotFound"})

    def do_POST(self):
        path = self.path.split("?")[0]
        body = self._body()
        if path == "/api/worktree":
            worktree = {"directory": "/tmp/mock/" + body.get("name", "wt"), "strategy": "worktree"}
            state["worktrees"].append(worktree)
            save()
            return self._send(200, worktree)
        if path == "/api/session":
            session = {
                "id": body.get("id"),
                # V2 nests the working directory under `location`.
                "location": {"directory": (body.get("location") or {}).get("directory", "")},
                "parentID": None,
                "running": True,
                "time": {"idle": None},
                "outcome": None,
            }
            state["sessions"].append(session)
            save()
            return self._send(200, {"data": session})
        if path.endswith("/prompt"):
            sid = path.split("/")[3]
            state["prompts"].append({"sessionID": sid, "id": body.get("id"), "text": body.get("text")})
            # By default the mock delivers a prompt it accepts; a test can hold
            # it in the inbox instead to model a queued, not yet delivered item.
            if body.get("id") not in [m["id"] for m in state["messages"]]:
                state["messages"].append({
                    "id": body.get("id"),
                    "sessionID": sid,
                    "type": "user",
                    "time": {"created": int(__import__("time").time() * 1000)},
                })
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
            return self._send(404, {"error": "SessionNotFound"})
        if path == "/mock/inbox":
            state["inbox"].append({"id": body.get("id", "msg_mock"), "sessionID": body.get("sessionID")})
            save()
            return self._send(200, {"data": state["inbox"]})
        if path == "/mock/form":
            form = {
                "id": body.get("id", "frm_mock"),
                "sessionID": body.get("sessionID"),
                "title": body.get("title", ""),
            }
            if body.get("directory"):
                form["directory"] = body["directory"]
            state["forms"].append(form)
            save()
            return self._send(200, {"data": state["forms"]})
        return self._send(404, {"error": "NotFound"})


if __name__ == "__main__":
    state["directory"] = os.environ.get("MOCK_DIRECTORY", "/tmp")
    save()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
