#!/usr/bin/env python3
"""Minimal OpenCode V2 mock: just enough of the API for Gilir's watcher.

Records every write to a JSON file so the e2e script can assert the exact
number of worktrees, sessions and prompts. It also speaks the parts of the
contract the watcher reads to classify a session tree: the inbox, delivered
message times, tagged 404s, location-scoped forms/permissions/shells, and the
server pid. Worktree directories are created under MOCK_WORKTREE_ROOT so the
watcher can stat a recorded worktree on retry.

Test controls under `/mock/...` switch the mock between the states a real
OpenCode server reaches on its own as an agent works.
"""
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE_PATH = sys.argv[2]
state = {
    "worktrees": [],
    "worktree_requests": [],
    "sessions": [],
    "prompts": [],
    "prompt_attempts": [],
    "faults": {},
    "forms": [],
    "permissions": [],
    "shells": [],
    # Messages OpenCode has accepted and delivered, keyed by session then id;
    # the value is the creation time in epoch-ms.
    "messages": {},
    # Messages still queued for delivery, keyed by session.
    "inbox": {},
    # Overrides for the process identity and location answers.
    "pid": None,
    "hold": False,
    "missing_locations": [],
    "untagged404": [],
}


def now_ms():
    return int(time.time() * 1000)


def save():
    with open(STATE_PATH, "w") as handle:
        json.dump(state, handle)


def worktree_root():
    default = os.path.join(os.path.dirname(os.path.abspath(STATE_PATH)), "worktrees")
    return os.environ.get("MOCK_WORKTREE_ROOT", default)


def consume_fault(name):
    """Consume one queued failure, optionally after accepting the request."""
    pending = state["faults"].get(name)
    if not pending:
        return None
    fault = pending[0]
    fault["times"] -= 1
    if fault["times"] <= 0:
        pending.pop(0)
    return fault


def find_session(sid):
    for session in state["sessions"]:
        if session["id"] == sid:
            return session
    return None


def inbox_of(sid):
    return state["inbox"].setdefault(sid, [])


def messages_of(sid):
    return state["messages"].setdefault(sid, {})


def session_directory(sid):
    session = find_session(sid)
    if session is None:
        return state.get("directory", "/tmp")
    return (session.get("location") or {}).get("directory", state.get("directory", "/tmp"))


def location_items(items, directory):
    return [item for item in items if item.get("directory") == directory]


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

    def _tagged_404(self, tag, message, **extra):
        payload = {"_tag": tag, "message": message}
        payload.update(extra)
        return self._send(404, payload)

    def _body(self):
        length = int(self.headers.get("content-length") or 0)
        if not length:
            return {}
        return json.loads(self.rfile.read(length))

    def _untagged(self, path):
        return any(path.startswith(prefix) for prefix in state["untagged404"])

    def do_GET(self):
        path = self.path.split("?")[0]
        query = self._query()
        if self._untagged(path):
            return self._send(404, {"error": "NotFound"})
        if path == "/api/info":
            return self._send(200, {"pid": state["pid"] or os.getpid()})
        if path == "/api/session/active":
            data = {s["id"]: {"type": "running"} for s in state["sessions"] if s.get("running")}
            return self._send(200, {"data": data})
        if path.startswith("/api/session/"):
            parts = path[len("/api/session/"):].split("/")
            sid = parts[0]
            session = find_session(sid)
            if session is None:
                return self._tagged_404(
                    "SessionNotFoundError", "session not found", sessionID=sid
                )
            if len(parts) == 1:
                return self._send(200, {"data": session})
            if len(parts) == 2 and parts[1] == "inbox":
                data = [{"id": mid, "type": "user"} for mid in inbox_of(sid)]
                return self._send(200, {"data": data})
            if len(parts) == 3 and parts[1] == "message":
                mid = parts[2]
                created = messages_of(sid).get(mid)
                if created is None:
                    return self._tagged_404(
                        "MessageNotFoundError",
                        "message not found",
                        sessionID=sid,
                        messageID=mid,
                    )
                return self._send(
                    200,
                    {
                        "data": {
                            "id": mid,
                            "type": "user",
                            "time": {"created": created},
                        }
                    },
                )
            return self._tagged_404("RouteNotFound", "no such session route")
        if path == "/api/location":
            directory = query.get("location[directory]", state["directory"])
            if directory in state["missing_locations"]:
                return self._tagged_404(
                    "LocationNotFoundError", "no such location", location=directory
                )
            return self._send(
                200,
                {"directory": directory, "project": {"id": "prj_mock"}},
            )
        if path == "/api/worktree":
            return self._send(200, state["worktrees"])
        if path.startswith("/api/form") or path.startswith("/api/permission") or path.startswith("/api/shell"):
            directory = query.get("location[directory]", "")
            if directory in state["missing_locations"]:
                return self._tagged_404(
                    "LocationNotFoundError", "no such location", location=directory
                )
            items = {
                "/api/form": state["forms"],
                "/api/permission/request": state["permissions"],
                "/api/shell": state["shells"],
            }[path]
            return self._send(
                200,
                {
                    "location": {"directory": directory},
                    "data": location_items(items, directory),
                },
            )
        return self._tagged_404("RouteNotFound", "no such route")

    def _query(self):
        query = {}
        if "?" in self.path:
            from urllib.parse import parse_qs
            for key, values in parse_qs(self.path.split("?", 1)[1]).items():
                query[key] = values[0]
        return query

    def do_POST(self):
        path = self.path.split("?")[0]
        body = self._body()
        if self._untagged(path):
            return self._send(404, {"error": "NotFound"})
        if path == "/api/worktree":
            state["worktree_requests"].append(body)
            fault = consume_fault("worktree")
            if fault is not None:
                save()
                return self._send(fault["status"], {"_tag": "WorktreeError", "message": "injected"})
            name = body.get("name", "wt")
            directory = os.path.join(worktree_root(), name)
            suffix = 2
            while os.path.exists(directory):
                directory = os.path.join(worktree_root(), f"{name}-{suffix}")
                suffix += 1
            os.makedirs(directory)
            worktree = {"directory": directory, "strategy": "worktree"}
            state["worktrees"].append(worktree)
            save()
            return self._send(200, worktree)
        if path == "/api/session":
            sid = body.get("id")
            existing = find_session(sid)
            if existing is not None:
                return self._send(200, {"data": existing})
            directory = (body.get("location") or {}).get("directory", "")
            now = now_ms()
            session = {
                "id": sid,
                # V2 nests the working directory under `location`.
                "location": {"directory": directory},
                "title": body.get("title", ""),
                "parentID": None,
                "running": False,
                "time": {"created": now, "updated": now, "idle": None},
                "outcome": None,
            }
            state["sessions"].append(session)
            messages_of(session["id"])
            save()
            return self._send(200, {"data": session})
        if path.endswith("/prompt") and path.startswith("/api/session/"):
            sid = path.split("/")[3]
            mid = body.get("id")
            state["prompt_attempts"].append({"sessionID": sid, "id": mid})
            session = find_session(sid)
            if session is None:
                save()
                return self._tagged_404(
                    "SessionNotFoundError", "session not found", sessionID=sid
                )
            fault = consume_fault("prompt")
            if fault is not None and not fault.get("after"):
                save()
                return self._send(fault["status"], {"_tag": "Unavailable", "message": "injected"})
            # A real server accepts the message and either delivers it to the
            # run or leaves it queued behind the current turn. `hold` selects
            # the queued case so an e2e can observe a prompt that has not been
            # delivered yet. A repeated id returns the original message.
            if mid not in inbox_of(sid) and mid not in messages_of(sid):
                state["prompts"].append(
                    {"sessionID": sid, "id": mid, "text": body.get("text")}
                )
                if state["hold"] and fault is None:
                    inbox_of(sid).append(mid)
                else:
                    now = now_ms()
                    messages_of(sid)[mid] = now
                    session["time"]["updated"] = now
                    session["running"] = True
            save()
            if fault is not None:
                return self._send(fault["status"], {"_tag": "Unavailable", "message": "injected"})
            return self._send(
                200, {"data": {"id": mid, "sessionID": sid, "type": "user"}}
            )
        # Test controls. A real OpenCode server changes session state as its
        # agent works; the mock needs an explicit switch for the same events.
        if path == "/mock/fault":
            name = body.get("path", "prompt")
            fault = {
                "status": int(body.get("status", 503)),
                "times": int(body.get("times", 1)),
                "after": bool(body.get("after")),
            }
            state["faults"].setdefault(name, []).append(fault)
            save()
            return self._send(200, {"data": state["faults"]})
        if path.startswith("/mock/session/"):
            sid = path[len("/mock/session/"):]
            session = find_session(sid)
            if session is None:
                return self._tagged_404(
                    "SessionNotFoundError", "session not found", sessionID=sid
                )
            if "running" in body:
                session["running"] = bool(body["running"])
            if "outcome" in body:
                session["outcome"] = body["outcome"]
            if "idle" in body:
                session["time"]["idle"] = body["idle"]
            session["time"]["updated"] = now_ms()
            if body.get("forget"):
                state["sessions"].remove(session)
                state["inbox"].pop(sid, None)
                state["messages"].pop(sid, None)
            save()
            return self._send(200, {"data": session})
        if path.startswith("/mock/deliver/"):
            sid = path[len("/mock/deliver/"):]
            delivered = messages_of(sid)
            for mid in inbox_of(sid):
                delivered[mid] = now_ms()
            state["inbox"][sid] = []
            session = find_session(sid)
            if session is not None:
                session["running"] = True
                session["time"]["updated"] = now_ms()
            save()
            return self._send(200, {"data": {"sessionID": sid}})
        if path == "/mock/pid":
            state["pid"] = body.get("pid")
            save()
            return self._send(200, {"pid": state["pid"] or os.getpid()})
        if path == "/mock/hold":
            state["hold"] = bool(body.get("hold", True))
            save()
            return self._send(200, {"hold": state["hold"]})
        if path == "/mock/session":
            sid = body.get("id", "ses_mock")
            now = now_ms()
            session = {
                "id": sid,
                "location": {"directory": body.get("directory", state["directory"])},
                "parentID": body.get("parentID"),
                "running": bool(body.get("running", False)),
                "time": {"created": now, "updated": now, "idle": None},
                "outcome": None,
            }
            state["sessions"].append(session)
            messages_of(sid)
            save()
            return self._send(200, {"data": session})
        if path == "/mock/form":
            sid = body.get("sessionID")
            directory = body.get("directory") or (
                session_directory(sid) if sid else state["directory"]
            )
            state["forms"].append(
                {
                    "id": body.get("id", "frm_mock"),
                    "sessionID": sid,
                    "title": body.get("title", ""),
                    "directory": directory,
                }
            )
            save()
            return self._send(200, {"data": state["forms"]})
        if path == "/mock/permission":
            sid = body.get("sessionID")
            directory = body.get("directory") or (
                session_directory(sid) if sid else state["directory"]
            )
            state["permissions"].append(
                {
                    "id": body.get("id", "per_mock"),
                    "sessionID": sid,
                    "action": body.get("action", ""),
                    "resources": body.get("resources", []),
                    "message": body.get("message", ""),
                    "directory": directory,
                }
            )
            save()
            return self._send(200, {"data": state["permissions"]})
        if path == "/mock/shell":
            directory = body.get("directory", state["directory"])
            state["shells"].append(
                {
                    "id": body.get("id", "sh_mock"),
                    "status": body.get("status", "running"),
                    "command": body.get("command", ""),
                    "cwd": directory,
                    "directory": directory,
                }
            )
            save()
            return self._send(200, {"data": state["shells"]})
        if path == "/mock/clear":
            directory = body.get("directory")
            if directory is None:
                state["forms"] = []
                state["permissions"] = []
                state["shells"] = []
            else:
                for key in ("forms", "permissions", "shells"):
                    state[key] = [i for i in state[key] if i.get("directory") != directory]
            save()
            return self._send(200, {"ok": True})
        if path == "/mock/location-missing":
            directory = body.get("directory")
            if directory is None:
                state["missing_locations"] = []
            else:
                state["missing_locations"].append(directory)
            save()
            return self._send(200, {"missing": state["missing_locations"]})
        if path == "/mock/untagged404":
            prefix = body.get("prefix")
            if prefix is None:
                state["untagged404"] = []
            else:
                state["untagged404"].append(prefix)
            save()
            return self._send(200, {"untagged404": state["untagged404"]})
        return self._tagged_404("RouteNotFound", "no such route")


if __name__ == "__main__":
    state["directory"] = os.environ.get("MOCK_DIRECTORY", "/tmp")
    save()
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
