#!/usr/bin/env python3
"""Transparent stdio observer for local Codex/Claude extension workers.

Reports IDs and lifecycle states only. Protocol bytes are forwarded unchanged;
prompts, responses, tool arguments, titles and environment values are never saved.
Non-protocol CLI invocations exec the original executable without a proxy.
"""
import ctypes
import json
import os
from pathlib import Path
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid


class BSDInfo(ctypes.Structure):
    _fields_ = ([(n, ctypes.c_uint32) for n in (
        "flags", "status", "xstatus", "pid", "ppid", "uid", "gid", "ruid", "rgid",
        "svuid", "svgid", "reserved")]
        + [("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)]
        + [(n, ctypes.c_uint32) for n in ("nfiles", "pgid", "jobc", "tdev", "tpgid")]
        + [("nice", ctypes.c_int32), ("seconds", ctypes.c_uint64), ("microseconds", ctypes.c_uint64)])


def identity(pid):
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    lib.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
    lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    info = BSDInfo()
    if lib.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info):
        raise OSError("Native identity unavailable")
    path = ctypes.create_string_buffer(4096)
    if lib.proc_pidpath(pid, path, len(path)) <= 0 or info.uid != os.getuid() or not info.seconds:
        raise OSError("Native identity unavailable")
    return {"pid": pid, "startSeconds": info.seconds, "startMicroseconds": info.microseconds,
            "path": os.fsdecode(path.value)}


def uptime():
    # Match ProcessInfo.systemUptime, including its behavior across sleep.
    class Timebase(ctypes.Structure):
        _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    lib.mach_absolute_time.restype = ctypes.c_uint64
    base = Timebase()
    lib.mach_timebase_info(ctypes.byref(base))
    return lib.mach_absolute_time() * base.numer / base.denom / 1e9


def valid_id(value):
    return (isinstance(value, str) and 0 < len(value) <= 128
            and all(c.isascii() and (c.isalnum() or c in "_-") for c in value))


class StateTracker:
    def __init__(self, provider, clock=uptime):
        self.provider = provider
        self.clock = clock
        self.chats = {}
        self.requests = {}
        self.approvals = {}
        self.lock = threading.RLock()
        self.claude_id = None
        self.turn_complete = False
        self.background = 0
        self.pending_users = set()
        self.commands = set()
        self.session_state = None
        self.desynchronized = False
        self.turns = {}
        self.detached = set()

    def detach(self, session):
        with self.lock:
            self.chats.pop(session, None)
            self.turns.pop(session, None)
            if len(self.detached) < 1024:
                self.detached.add(session)
            else:
                self.invalidate()

    def can_stop(self, session):
        chat = self.chats.get(session)
        if not chat or chat["state"] == "unknown" or self.desynchronized:
            return False
        if self.provider == "claude":
            return session == self.claude_id and len(self.chats) == 1
        return chat["state"] == "finished" or session in self.turns

    def set(self, session, state):
        if not valid_id(session):
            return
        if self.provider == "codex" and session in self.detached:
            return  # Late notifications cannot resurrect a successfully detached chat.
        if session not in self.chats and len(self.chats) >= 512:
            self.invalidate()
            return
        if self.desynchronized:
            state = "unknown"
        old = self.chats.get(session)
        if old is None or old["state"] != state:
            self.chats[session] = {"id": session, "state": state, "stateSinceUptime": self.clock()}

    def invalidate(self):
        with self.lock:
            self.desynchronized = True
            for session in list(self.chats):
                self.set(session, "unknown")

    def snapshot(self):
        with self.lock:
            return [dict(v, canStop=self.can_stop(v["id"])) for v in self.chats.values()]

    def observe(self, message, outgoing=False):
        if not isinstance(message, dict):
            return
        with self.lock:
            if self.provider == "codex":
                self.codex(message, outgoing)
            else:
                self.claude(message, outgoing)

    def codex_status(self, session, status):
        if not isinstance(status, dict):
            self.set(session, "unknown")
            return
        kind = status.get("type")
        flags = status.get("activeFlags", [])
        if kind == "notLoaded":
            self.chats.pop(session, None)
            self.turns.pop(session, None)
        elif kind == "idle":
            self.set(session, "finished")
        elif kind == "active":
            if "waitingOnApproval" in flags:
                self.set(session, "waitingForApproval")
            elif "waitingOnUserInput" in flags:
                self.set(session, "waitingForInput")
            else:
                self.set(session, "working")
        else:
            self.set(session, "unknown")

    def codex(self, m, outgoing):
        method = m.get("method", "")
        params = m.get("params") or {}
        if not isinstance(params, dict):
            return
        session = params.get("threadId")
        key = str(m.get("id"))
        if outgoing:
            if method in ("thread/start", "thread/resume", "thread/read") and "id" in m:
                if len(self.requests) < 1024:
                    self.requests[key] = method
                else:
                    self.invalidate()
            if method in ("turn/start", "turn/steer", "thread/queue/add"):
                self.detached.discard(session)
                self.set(session, "working")
            # An approval reply does not mean the turn has finished.
            if key in self.approvals and ("result" in m or "error" in m):
                self.set(self.approvals.pop(key), "working")
            return
        if valid_id(session) and session in self.detached:
            return
        if key in self.requests and ("result" in m or "error" in m):
            requested = self.requests.pop(key)
            thread = (m.get("result") or {}).get("thread", {})
            if isinstance(thread, dict):
                if requested in ("thread/start", "thread/resume"):
                    self.detached.discard(thread.get("id"))
                self.codex_status(thread.get("id"), thread.get("status"))
                for turn in thread.get("turns") or []:
                    if isinstance(turn, dict) and turn.get("status") == "inProgress" and valid_id(turn.get("id")):
                        self.turns[thread.get("id")] = turn["id"]
        elif outgoing is False and "result" in m:
            turn = (m.get("result") or {}).get("turn")
            if isinstance(turn, dict) and valid_id(turn.get("threadId")) and valid_id(turn.get("id")):
                self.turns[turn["threadId"]] = turn["id"]
        if method == "thread/started":
            thread = params.get("thread", {})
            if isinstance(thread, dict):
                self.codex_status(thread.get("id"), thread.get("status"))
        elif method == "thread/status/changed":
            self.codex_status(session, params.get("status"))
        elif method == "turn/started":
            self.set(session, "working")
            turn = params.get("turn") or {}
            if valid_id(session) and valid_id(turn.get("id")):
                self.turns[session] = turn["id"]
        elif method == "turn/completed":
            self.turns.pop(session, None)
            status = (params.get("turn") or {}).get("status")
            self.set(session, "finished" if status in ("completed", "interrupted") else "unknown")
        elif method in ("thread/closed", "thread/archived", "thread/deleted"):
            self.chats.pop(session, None)
            self.turns.pop(session, None)
        elif method.endswith("requestApproval") or method == "item/tool/requestUserInput":
            self.set(session, "waitingForInput" if method.endswith("requestUserInput") else "waitingForApproval")
            if "id" in m and valid_id(session) and len(self.approvals) < 1024:
                self.approvals[key] = session
        elif method == "error":
            self.set(session, "unknown")

    def claude_refresh(self):
        if not self.claude_id:
            return
        if self.approvals:
            state = ("waitingForApproval" if "waitingForApproval" in self.approvals.values()
                     else "waitingForInput")
        elif self.session_state == "requires_action":
            state = "waitingForInput"
        elif self.background or self.pending_users or self.commands:
            state = "working"
        elif self.turn_complete and self.session_state in (None, "idle"):
            state = "finished"
        elif self.session_state in ("running", "busy", "working"):
            state = "working"
        else:
            state = "unknown"
        self.set(self.claude_id, state)

    def claude(self, m, outgoing):
        session = m.get("session_id")
        if valid_id(session):
            self.claude_id = session
        kind = m.get("type")
        subtype = m.get("subtype")
        if outgoing:
            if kind == "user":
                self.turn_complete = False
                # uuid prevents a result for an earlier prompt marking a queued prompt finished.
                uid = m.get("uuid")
                self.pending_users.add(uid if valid_id(uid) else "pending")
                if len(self.pending_users) > 1024:
                    self.pending_users.clear()
                    self.invalidate()
                self.session_state = "working"
            elif kind == "control_response":
                response = m.get("response") or {}
                if self.approvals.pop(response.get("request_id"), None) is not None:
                    self.session_state = "working"
            self.claude_refresh()
            return
        if kind == "control_request":
            request = m.get("request") or {}
            if request.get("subtype") in ("can_use_tool", "user_dialog"):
                key = m.get("request_id")
                if valid_id(key) and len(self.approvals) < 1024:
                    self.approvals[key] = ("waitingForInput" if request.get("subtype") == "user_dialog"
                                           else "waitingForApproval")
                else:
                    self.invalidate()
        elif kind == "control_cancel_request":
            self.approvals.pop(m.get("request_id"), None)
        elif kind == "result":
            uid = m.get("user_message_uuid")
            if valid_id(uid):
                self.pending_users.discard(uid)
                self.pending_users.discard("pending")
            else:
                self.pending_users.discard("pending")
            self.turn_complete = m.get("is_error") is not True
            self.session_state = "idle" if self.turn_complete else None
        elif kind == "system" and subtype == "session_state_changed":
            self.session_state = m.get("state")
        elif kind == "system" and subtype == "background_tasks_changed":
            tasks = m.get("tasks")
            # Include ambient tasks as well: no background work is considered disposable.
            self.background = len(tasks) if isinstance(tasks, list) else 1
        elif kind == "command_lifecycle":
            key = m.get("command_uuid")
            if valid_id(key):
                if m.get("state") in ("queued", "started"):
                    self.commands.add(key)
                    if len(self.commands) > 1024:
                        self.commands.clear()
                        self.invalidate()
                elif m.get("state") in ("completed", "cancelled", "discarded", "refused"):
                    self.commands.discard(key)
        elif kind in ("assistant", "stream_event"):
            self.turn_complete = False
            self.session_state = "working"
        elif kind == "system" and subtype == "init":
            self.turn_complete = False
        self.claude_refresh()


class LineObserver:
    """Bounded parsing independent of forwarding; large protocol lines pass unchanged."""
    limit = 1_048_576

    def __init__(self, tracker, outgoing=False):
        self.tracker = tracker
        self.outgoing = outgoing
        self.buffer = bytearray()
        self.skipping = False

    def feed(self, data):
        for part in data.splitlines(keepends=True):
            end = part.endswith(b"\n")
            if not self.skipping:
                if len(self.buffer) + len(part) <= self.limit:
                    self.buffer.extend(part)
                else:
                    self.buffer.clear()
                    self.skipping = True
                    self.tracker.invalidate()
            if end:
                if not self.skipping:
                    try:
                        self.tracker.observe(json.loads(self.buffer), self.outgoing)
                    except (ValueError, TypeError, AttributeError):
                        self.tracker.invalidate()
                self.buffer.clear()
                self.skipping = False


def publish(directory, process, tracker, control_token=None):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or directory.stat().st_uid != os.getuid():
        raise OSError("Untrusted activity directory")
    directory.chmod(0o700)
    payload = {"version": 1, **process, "provider": tracker.provider,
               "chats": tracker.snapshot(), "uptime": tracker.clock()}
    if control_token:
        payload["controlToken"] = control_token
    # State transitions are sampled before uptime, so stateSince never exceeds uptime.
    fd, path = tempfile.mkstemp(prefix=".report-", dir=directory)
    try:
        with os.fdopen(fd, "w") as target:
            json.dump(payload, target, separators=(",", ":"))
        os.replace(path, directory / (str(process["pid"]) + ".json"))
    finally:
        if os.path.exists(path):
            os.unlink(path)


def write_all(fd, data):
    view = memoryview(data)
    while view:
        count = os.write(fd, view)
        view = view[count:]


class ProtocolTransport:
    """Serialize injected RPCs at line boundaries and consume only our replies."""
    def __init__(self, tracker, send, output):
        self.tracker, self.send, self.output = tracker, send, output
        self.prefix = "ramcleaner_" + uuid.uuid4().hex + "_"
        self.input_condition = threading.Condition()
        self.boundary = True
        self.closed = False
        self.pending = {}
        self.pending_lock = threading.Lock()
        self.buffer = bytearray()
        self.skipping = False
        self.input_observer = LineObserver(tracker, outgoing=True)

    def input(self, data):
        with self.input_condition:
            self.input_observer.feed(data)
            self.send(data)
            self.boundary = data.endswith(b"\n")
            self.input_condition.notify_all()

    def close_input(self):
        with self.input_condition:
            self.closed = True
            self.input_condition.notify_all()

    def rpc(self, method, params):
        key = self.prefix + uuid.uuid4().hex
        event, result = threading.Event(), {}
        with self.pending_lock:
            self.pending[key] = (event, result)
        try:
            with self.input_condition:
                if not self.input_condition.wait_for(lambda: self.boundary or self.closed, timeout=3) or self.closed:
                    raise ValueError("The chat connection is busy or closed. Try again.")
                self.send(json.dumps({"id": key, "method": method, "params": params}).encode() + b"\n")
            if not event.wait(5):
                raise ValueError("The backend has not confirmed Stop. Refresh before trying again.")
            if "error" in result:
                raise ValueError("The backend rejected Stop; the chat may have changed. Refresh and try again.")
            return result.get("result") or {}
        finally:
            with self.pending_lock:
                self.pending.pop(key, None)

    def output_bytes(self, data):
        for part in data.splitlines(keepends=True):
            end = part.endswith(b"\n")
            if self.skipping:
                self.output(part)
            elif len(self.buffer) + len(part) > LineObserver.limit:
                self.tracker.invalidate()
                self.output(bytes(self.buffer) + part)
                self.buffer.clear()
                self.skipping = True
            else:
                self.buffer.extend(part)
            if end:
                if not self.skipping:
                    raw = bytes(self.buffer)
                    ours = False
                    try:
                        message = json.loads(raw)
                        key = message.get("id") if isinstance(message, dict) else None
                        ours = isinstance(key, str) and key.startswith(self.prefix)
                        if ours:
                            with self.pending_lock:
                                pending = self.pending.get(key)
                                if pending:
                                    pending[1].update(message)
                                    pending[0].set()
                        else:
                            self.tracker.observe(message)
                    except (ValueError, TypeError, AttributeError):
                        self.tracker.invalidate()
                    if not ours:
                        self.output(raw)
                self.buffer.clear()
                self.skipping = False

    def finish_output(self):
        if self.buffer:
            self.output(bytes(self.buffer))
            self.buffer.clear()


class StopController:
    def __init__(self, directory, process, tracker, transport, child):
        self.process, self.tracker, self.transport, self.child = process, tracker, transport, child
        self.token = uuid.uuid4().hex
        self.path = directory / (str(process["pid"]) + ".sock")
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.bind(str(self.path))  # Never replace an existing control endpoint.
        self.path.chmod(0o600)
        self.socket.listen(2)
        self.socket.settimeout(.5)

    def stop(self, request):
        if request.get("controlToken") != self.token or any(request.get(k) != v for k, v in self.process.items()):
            raise ValueError("The chat process changed. Refresh before trying again.")
        if identity(self.child.pid) != self.process:
            raise ValueError("The original chat process has exited.")
        session = request.get("chatID")
        with self.tracker.lock:
            if not valid_id(session) or not self.tracker.can_stop(session):
                raise ValueError("This chat cannot be stopped individually with its current state.")
            chat = self.tracker.chats[session]
            if (request.get("expectedState") != chat["state"]
                    or request.get("expectedStateSinceUptime") != chat["stateSinceUptime"]):
                raise ValueError("The chat's activity changed. Refresh before trying again.")
            turn = self.tracker.turns.get(session)
            finished = chat["state"] == "finished"
        if self.tracker.provider == "claude":
            self.child.terminate()
            try:
                self.child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                raise ValueError("Stop was sent, but the Claude worker has not exited yet.")
            return "Claude chat worker stopped."
        if not finished:
            self.transport.rpc("turn/interrupt", {"threadId": session, "turnId": turn})
        self.transport.rpc("thread/backgroundTerminals/clean", {"threadId": session})
        result = self.transport.rpc("thread/unsubscribe", {"threadId": session})
        if result.get("status") not in ("unsubscribed", "notSubscribed", "notLoaded"):
            raise ValueError("Codex did not confirm releasing the chat subscription.")
        self.tracker.detach(session)
        return "Codex chat stopped and detached. The backend may retain its memory until it unloads the thread."

    def serve(self, done):
        while not done.is_set():
            try:
                connection, _ = self.socket.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with connection:
                connection.settimeout(2)
                try:
                    data = bytearray()
                    while b"\n" not in data and len(data) <= 4096:
                        chunk = connection.recv(4096)
                        if not chunk:
                            break
                        data.extend(chunk)
                    if len(data) > 4096:
                        raise ValueError("Invalid Stop request")
                    message = self.stop(json.loads(data))
                    reply = {"ok": True, "message": message}
                except (OSError, ValueError, TypeError, AttributeError) as error:
                    reply = {"ok": False, "message": str(error)}
                try:
                    connection.sendall(json.dumps(reply).encode() + b"\n")
                except OSError:
                    pass

    def close(self):
        self.socket.close()
        self.path.unlink(missing_ok=True)


def stop_client(request, directory=None):
    directory = directory or Path.home() / "Library/Application Support/RamCleaner/Agents"
    pid = request.get("pid")
    if not isinstance(pid, int) or pid <= 0 or not valid_id(request.get("chatID")):
        raise ValueError("Invalid chat identity")
    process = identity(pid)
    if any(request.get(k) != v for k, v in process.items()):
        raise ValueError("The original chat process has exited or changed.")
    path = directory / (str(pid) + ".sock")
    info = path.lstat()
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ValueError("Chat control is unavailable. Enable the updated bridge and reopen the chat.")
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(25)
        connection.connect(str(path))
        connection.sendall(json.dumps(request).encode() + b"\n")
        data = bytearray()
        while b"\n" not in data and len(data) <= 4096:
            chunk = connection.recv(4096)
            if not chunk:
                break
            data.extend(chunk)
        if len(data) > 4096:
            raise ValueError("Invalid chat control response")
        return json.loads(data)


def proxy(provider, binary, args, directory=None):
    directory = directory or Path.home() / "Library/Application Support/RamCleaner/Agents"
    child = subprocess.Popen([binary, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    tracker = StateTracker(provider)
    process = None
    for _ in range(100):
        try:
            process = identity(child.pid)
            if process["path"] == os.path.realpath(binary):
                break
        except OSError:
            pass
        if child.poll() is not None:
            break
        time.sleep(.01)
    if process and process["path"] != os.path.realpath(binary):
        process = None
    done = threading.Event()
    transport = ProtocolTransport(tracker, lambda data: write_all(child.stdin.fileno(), data),
                                  lambda data: write_all(1, data))
    controller = None
    if process:
        try:
            publish(directory, process, tracker)
            controller = StopController(directory, process, tracker, transport, child)
        except OSError:
            pass  # Observation continues when the control endpoint is unavailable.

    def heartbeat():
        while not done.is_set():
            if process:
                try:
                    publish(directory, process, tracker, controller.token if controller else None)
                except (OSError, ValueError):
                    pass  # Reporting never blocks or breaks the agent protocol.
            done.wait(2)

    def forward_input():
        try:
            while True:
                data = os.read(0, 16_384)
                if not data:
                    break
                transport.input(data)
        except (BrokenPipeError, OSError):
            pass
        finally:
            transport.close_input()
            child.stdin.close()

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, lambda value, frame: child.send_signal(value) if child.poll() is None else None)
    heartbeat_thread = threading.Thread(target=heartbeat, daemon=True)
    heartbeat_thread.start()
    control_thread = None
    if controller:
        control_thread = threading.Thread(target=controller.serve, args=(done,), daemon=True)
        control_thread.start()
    threading.Thread(target=forward_input, daemon=True).start()
    try:
        while True:
            data = os.read(child.stdout.fileno(), 16_384)
            if not data:
                break
            transport.output_bytes(data)
    except (BrokenPipeError, OSError):
        if child.poll() is None:
            child.terminate()
    finally:
        status = child.wait()
        transport.finish_output()
        done.set()
        heartbeat_thread.join(timeout=3)
        if control_thread:
            control_thread.join(timeout=2)
        if controller:
            controller.close()
        if process:
            try:
                (directory / (str(process["pid"]) + ".json")).unlink(missing_ok=True)
            except OSError:
                pass
    return status if status >= 0 else 128 - status


def main(provider=None):
    provider = provider or Path(sys.argv[0]).name.split("-")[0]
    args = sys.argv[1:]
    if provider == "claude":
        # VS Code supplies its bundled Claude binary as the first wrapper argument.
        if not args or not os.path.isfile(args[0]):
            raise SystemExit("Claude wrapper requires the bundled executable as its first argument")
        binary, args = args[0], args[1:]
    elif provider == "codex":
        config = json.loads((Path(__file__).resolve().parent / "config.json").read_text())
        binary = config["codexBinary"]
        if not os.path.isfile(binary):
            if not config.get("bundledCodex", False):
                raise SystemExit("Configured Codex executable is missing; restore it or reinstall the bridge")
            # Bundled paths change on extension updates; resolve the matching version afresh.
            candidates = list((Path.home() / ".vscode/extensions").glob("openai.chatgpt-*/bin/macos-aarch64/codex"))
            if not candidates:
                raise SystemExit("Codex binary missing; reinstall the RamCleaner bridge")
            binary = str(max(candidates, key=lambda p: p.stat().st_mtime))
    else:
        raise SystemExit("Launch using codex-bridge or claude-bridge")
    protocol = "app-server" in args if provider == "codex" else "stream-json" in args
    if not protocol:
        os.execv(binary, [binary, *args])
    raise SystemExit(proxy(provider, binary, args))


if __name__ == "__main__":
    if sys.argv[1:] == ["--stop"]:
        try:
            raw = sys.stdin.buffer.read(4097)
            if len(raw) > 4096:
                raise ValueError("Invalid Stop request")
            print(json.dumps(stop_client(json.loads(raw))))
        except (OSError, ValueError, TypeError, AttributeError) as error:
            print(json.dumps({"ok": False, "message": str(error)}))
            sys.exit(1)
    else:
        main()
