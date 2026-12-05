#!/usr/bin/env python3
"""Minimal OpenCode V2 mock: just enough of the API for Gilir's bootstrap.

Records every write to a JSON file so the e2e script can assert the exact
number of worktrees, sessions and prompts. Worktree directories are created on
disk under MOCK_WORKTREE_ROOT so the watcher can check a recorded worktree still
exists.
"""
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_PATH = sys.argv[2]
state = {
    "worktrees": [],
    "worktree_requests": [],
    "sessions": [],
    "prompts": [],
    "prompt_attempts": [],
    "forms": [],
    "permissions": [],
    "shells": [],
    "faults": {},
}


def save():
    with open(STATE_PATH, "w") as handle:
        json.dump(state, handle)


def worktree_root():
    # Keep created worktrees next to this run's state file unless the caller
    # names a directory, so a test never leaves directories in /tmp.
    default = os.path.join(os.path.dirname(os.path.abspath(STATE_PATH)), "worktrees")
    return os.environ.get("MOCK_WORKTREE_ROOT", default)


def find_session(sid):
    for session in state["sessions"]:
        if session["id"] == sid:
            return session
    return None


def consume_fault(name):
    """Pop the next fault for a route, if one is queued.

    A fault is a dict of ``status``, ``times`` and, for a prompt, ``after``:
    with ``after`` the message is accepted and delivered before the error is
    returned (a lost response); without it the request is refused outright.
    """
    pending = state["faults"].get(name)
    if not pending:
        return None
    fault = dict(pending[0])
    fault["times"] -= 1
    if fault["times"] <= 0:
        pending.pop(0)
    return fault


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
        if path.startswith("/api/session/") and path.endswith("/inbox"):
            return self._send(200, {"data": []})
        if path.startswith("/api/session/"):
            sid = path[len("/api/session/"):]
            session = find_session(sid)
            if session is None:
                return self._send(404, {"_tag": "SessionNotFoundError", "sessionID": sid})
            return self._send(200, {"data": session})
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
        return self._send(404, {"error": "NotFound"})

    def do_POST(self):
        path = self.path.split("?")[0]
        body = self._body()
        if path == "/api/worktree":
            fault = consume_fault("worktree")
            state["worktree_requests"].append(body)
            if fault is not None:
                save()
                return self._send(fault["status"], {"_tag": "WorktreeError", "message": "injected"})
            name = body.get("name", "wt")
            directory = os.path.join(worktree_root(), name)
            suffix = 2
            while os.path.exists(directory):
                directory = os.path.join(worktree_root(), "%s-%d" % (name, suffix))
                suffix += 1
            os.makedirs(os.path.join(directory, ".git"), exist_ok=True)
            worktree = {"directory": directory, "strategy": "worktree"}
            state["worktrees"].append(worktree)
            save()
            return self._send(200, worktree)
        if path == "/api/session":
            sid = body.get("id")
            existing = find_session(sid)
            if existing is not None:
                # OpenCode returns an existing session with the same id unchanged.
                return self._send(200, {"data": existing})
            session = {
                "id": sid,
                # V2 nests the working directory under `location`.
                "location": {"directory": (body.get("location") or {}).get("directory", "")},
                "title": body.get("title", ""),
                "parentID": None,
                # A session is created idle; an accepted prompt starts the run.
                "running": False,
                "time": {"idle": None},
                "outcome": None,
            }
            state["sessions"].append(session)
            save()
            return self._send(200, {"data": session})
        if path.endswith("/prompt"):
            parts = path.split("/")
            sid = parts[3]
            message_id = body.get("id")
            state["prompt_attempts"].append({"sessionID": sid, "id": message_id})
            fault = consume_fault("prompt")
            session = find_session(sid)
            if session is None:
                return self._send(404, {"_tag": "SessionNotFoundError", "sessionID": sid})
            if fault is not None and not fault.get("after"):
                # Refused before acceptance: nothing is stored or started.
                save()
                return self._send(fault["status"], {"_tag": "Unavailable", "message": "injected"})
            # The message is accepted. Resending the same message id returns the
            # original message.
            if not any(p["id"] == message_id for p in state["prompts"]):
                state["prompts"].append({"sessionID": sid, "id": message_id, "text": body.get("text")})
            session["running"] = True
            if fault is not None and fault.get("after"):
                # Accepted and delivered, but the response is lost: the client
                # cannot tell, so it must observe the running session instead of
                # resending or failing the task.
                save()
                return self._send(fault["status"], {"_tag": "Unavailable", "message": "injected"})
            save()
            return self._send(200, {"data": {"id": message_id, "sessionID": sid, "type": "user"}})
        # Test controls. A real OpenCode server changes session state as its
        # agent works; the mock needs an explicit switch for the same events.
        if path == "/mock/fault":
            name = body.get("path", "prompt")
            status = int(body.get("status", 503))
            times = int(body.get("times", 1))
            fault = {"status": status, "times": times}
            if body.get("after"):
                fault["after"] = True
            state["faults"].setdefault(name, []).append(fault)
            save()
            return self._send(200, {"data": state["faults"]})
        if path.startswith("/mock/session/"):
            sid = path[len("/mock/session/"):]
            session = find_session(sid)
            if session is None:
                return self._send(404, {"error": "SessionNotFound"})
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
        if path == "/mock/form":
            state["forms"].append({
                "id": body.get("id", "frm_mock"),
                "sessionID": body.get("sessionID"),
                "title": body.get("title", ""),
            })
            save()
            return self._send(200, {"data": state["forms"]})
        return self._send(404, {"error": "NotFound"})


if __name__ == "__main__":
    state["directory"] = os.environ.get("MOCK_DIRECTORY", "/tmp")
    os.makedirs(worktree_root(), exist_ok=True)
    save()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
