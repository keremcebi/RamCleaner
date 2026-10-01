import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import threading

from bridge import StateTracker, LineObserver, publish, identity, uptime, ProtocolTransport, StopController, stop_client
from install import set_properties, remove_property, spans, install, disable


class TrackerTests(unittest.TestCase):
    def tracker(self, provider):
        return StateTracker(provider, clock=lambda: 600.0)

    def state(self, tracker, session="session_1"):
        return next(c["state"] for c in tracker.snapshot() if c["id"] == session)

    def test_codex_shared_host_tracks_threads_and_approvals_separately(self):
        t = self.tracker("codex")
        t.observe({"method": "turn/started", "params": {"threadId": "session_1"}})
        t.observe({"method": "turn/started", "params": {"threadId": "session_2"}})
        t.observe({"method": "turn/completed", "params": {"threadId": "session_1", "turn": {"status": "completed"}}})
        self.assertEqual(self.state(t), "finished")
        self.assertEqual(self.state(t, "session_2"), "working")
        t.observe({"id": 12, "method": "item/commandExecution/requestApproval", "params": {"threadId": "session_2"}})
        self.assertEqual(self.state(t, "session_2"), "waitingForApproval")
        t.observe({"id": 12, "result": {"decision": "accept"}}, outgoing=True)
        self.assertEqual(self.state(t, "session_2"), "working")
        t.observe({"method": "thread/closed", "params": {"threadId": "session_1"}})
        self.assertEqual(len(t.snapshot()), 1)

    def test_codex_status_unknown_errors_and_resumed_threads(self):
        t = self.tracker("codex")
        t.observe({"id": 1, "method": "thread/resume", "params": {"threadId": "session_1"}}, outgoing=True)
        t.observe({"id": 1, "result": {"thread": {"id": "session_1", "status": {"type": "idle"}}}})
        self.assertEqual(self.state(t), "finished")
        t.observe({"method": "thread/status/changed", "params": {"threadId": "session_1", "status": {"type": "active", "activeFlags": ["waitingOnUserInput"]}}})
        self.assertEqual(self.state(t), "waitingForInput")
        t.observe({"method": "turn/completed", "params": {"threadId": "session_1", "turn": {"status": "failed"}}})
        self.assertEqual(self.state(t), "unknown")
        t.observe({"method": "thread/status/changed", "params": {"threadId": "session_1", "status": {"type": "notLoaded"}}})
        self.assertEqual(t.snapshot(), [])

    def test_claude_result_does_not_hide_background_work_or_queued_prompts(self):
        t = self.tracker("claude")
        t.observe({"type": "system", "subtype": "init", "session_id": "session_1"})
        t.observe({"type": "user", "uuid": "prompt_1", "message": {"content": "PRIVATE"}}, outgoing=True)
        t.observe({"type": "user", "uuid": "prompt_2"}, outgoing=True)
        t.observe({"type": "result", "user_message_uuid": "prompt_1", "is_error": False})
        self.assertEqual(self.state(t), "working")
        t.observe({"type": "system", "subtype": "background_tasks_changed", "tasks": [{"ambient": True}]})
        t.observe({"type": "result", "user_message_uuid": "prompt_2", "is_error": False})
        self.assertEqual(self.state(t), "working")
        t.observe({"type": "system", "subtype": "background_tasks_changed", "tasks": []})
        self.assertEqual(self.state(t), "finished")
        self.assertNotIn("PRIVATE", json.dumps(t.snapshot()))

    def test_claude_permission_pending_is_never_finished(self):
        t = self.tracker("claude")
        t.observe({"type": "system", "subtype": "init", "session_id": "session_1"})
        t.observe({"type": "control_request", "request_id": "req_1", "request": {"subtype": "can_use_tool"}})
        self.assertEqual(self.state(t), "waitingForApproval")
        t.observe({"type": "result", "is_error": False})
        self.assertEqual(self.state(t), "waitingForApproval")
        t.observe({"type": "control_response", "response": {"request_id": "req_1"}}, outgoing=True)
        self.assertEqual(self.state(t), "working")
        t.observe({"type": "system", "subtype": "session_state_changed", "state": "requires_action"})
        self.assertEqual(self.state(t), "waitingForInput")

    def test_claude_failed_result_stays_unknown(self):
        t = self.tracker("claude")
        t.observe({"type": "system", "subtype": "init", "session_id": "session_1"})
        t.observe({"type": "result", "is_error": True})
        self.assertEqual(self.state(t), "unknown")

    def test_claude_input_and_unrelated_control_replies_preserve_finished_state(self):
        t = self.tracker("claude")
        t.observe({"type": "system", "subtype": "init", "session_id": "session_1"})
        t.observe({"type": "result", "is_error": False})
        t.observe({"type": "control_response", "response": {"request_id": "metadata"}}, outgoing=True)
        self.assertEqual(self.state(t), "finished")
        t.observe({"type": "control_request", "request_id": "dialog",
                   "request": {"subtype": "user_dialog"}})
        self.assertEqual(self.state(t), "waitingForInput")
        t.observe({"type": "control_response", "response": {"request_id": "dialog"}}, outgoing=True)
        self.assertEqual(self.state(t), "working")

    def test_observer_handles_chunk_boundaries_and_bounds_memory(self):
        t = self.tracker("codex")
        observer = LineObserver(t)
        data = json.dumps({"method": "turn/started", "params": {"threadId": "session_1"}}).encode() + b"\n"
        for byte in data:
            observer.feed(bytes([byte]))
        self.assertEqual(self.state(t), "working")
        observer.feed(b"x" * (observer.limit + 1))
        self.assertEqual(len(observer.buffer), 0)
        self.assertEqual(self.state(t), "unknown")
        observer.feed(b"\n")
        observer.feed(b"{invalid}\n")
        self.assertEqual(self.state(t), "unknown")
        # Lost protocol coverage cannot become a false finished-chat recommendation.
        observer.feed(json.dumps({"method": "turn/completed", "params": {
            "threadId": "session_1", "turn": {"status": "completed"}}}).encode() + b"\n")
        self.assertEqual(self.state(t), "unknown")

    def test_native_identity_clock_and_private_atomic_report(self):
        with tempfile.TemporaryDirectory() as directory:
            t = StateTracker("codex")
            t.set("session_1", "finished")
            process = identity(os.getpid())
            publish(Path(directory), process, t)
            report = Path(directory) / (str(os.getpid()) + ".json")
            payload = json.loads(report.read_text())
            self.assertEqual(payload["startSeconds"], process["startSeconds"])
            self.assertLessEqual(payload["chats"][0]["stateSinceUptime"], payload["uptime"])
            self.assertEqual(report.stat().st_mode & 0o777, 0o600)
            # Python's monotonic epoch can include sleep; compare elapsed time only.
            before = uptime()
            time.sleep(.02)
            self.assertGreater(uptime(), before)
            self.assertLess(uptime() - before, 1)

    def test_proxy_preserves_protocol_bytes_stderr_and_exit_status(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "fixture.py"
            fixture.write_text("import os,sys,time\nprint('fixture stderr',file=sys.stderr,flush=True)\ntime.sleep(.1)\nwhile True:\n d=os.read(0,16384)\n if not d:break\n os.write(1,d)\nsys.exit(7)\n")
            driver = "import os,sys;from pathlib import Path;from bridge import proxy,identity;sys.exit(proxy('codex',identity(os.getpid())['path'],[sys.argv[1]],Path(sys.argv[2])))"
            data = ('{"message":"' + '界' * 400_000 + '"}\n').encode()
            process = subprocess.run([sys.executable, "-c", driver, str(fixture), directory],
                                     input=data, capture_output=True, timeout=15, cwd=Path(__file__).parent)
            self.assertEqual(process.stdout, data)
            self.assertEqual(process.stderr, b"fixture stderr\n")
            self.assertEqual(process.returncode, 7)
            self.assertEqual(list(Path(directory).glob("*.json")), [])


class StopTests(unittest.TestCase):
    def test_proxy_control_socket_stops_one_chat_without_leaking_internal_rpc_replies(self):
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "protocol.py"
            fixture.write_text('''import json,sys
def emit(value):
 print(json.dumps(value),flush=True)
emit({"method":"thread/status/changed","params":{"threadId":"one","status":{"type":"idle"}}})
emit({"method":"turn/started","params":{"threadId":"two","turn":{"id":"turn_two"}}})
for raw in sys.stdin:
 request=json.loads(raw)
 result={"status":"unsubscribed"} if request.get("method")=="thread/unsubscribe" else {}
 emit({"id":request.get("id"),"result":result})
''')
            driver = "import os,sys;from pathlib import Path;from bridge import proxy,identity;sys.exit(proxy('codex',identity(os.getpid())['path'],[sys.argv[1]],Path(sys.argv[2])))"
            worker = subprocess.Popen([sys.executable, "-c", driver, str(fixture), directory],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=Path(__file__).parent)
            try:
                report = None
                for _ in range(300):
                    reports = list(Path(directory).glob("*.json"))
                    if reports:
                        candidate = json.loads(reports[0].read_text())
                        if candidate.get("controlToken") and {c["id"] for c in candidate["chats"]} == {"one", "two"}:
                            report = candidate
                            break
                    time.sleep(.01)
                self.assertIsNotNone(report)
                chat = next(c for c in report["chats"] if c["id"] == "one")
                request = {k: report[k] for k in ("pid", "path", "startSeconds", "startMicroseconds", "controlToken")}
                request.update(chatID="one", expectedState=chat["state"], expectedStateSinceUptime=chat["stateSinceUptime"])
                result = stop_client(request, Path(directory))
                self.assertTrue(result["ok"], result)
                for _ in range(300):
                    current = json.loads(reports[0].read_text())
                    if [c["id"] for c in current["chats"]] == ["two"]:
                        break
                    time.sleep(.01)
                self.assertEqual(current["chats"][0]["state"], "working")
                self.assertEqual([c["id"] for c in current["chats"]], ["two"])
                worker.stdin.close()
                worker.stdin = None
                output, errors = worker.communicate(timeout=10)
                self.assertEqual(worker.returncode, 0, errors)
                self.assertNotIn(b"ramcleaner_", output)
                self.assertEqual(len(output.splitlines()), 2)
                self.assertEqual(list(Path(directory).glob("*.sock")), [])
            finally:
                if worker.poll() is None:
                    worker.terminate()
                    worker.wait(timeout=10)
                for pipe in (worker.stdin, worker.stdout, worker.stderr):
                    if pipe:
                        pipe.close()

    def test_injected_rpc_responses_are_hidden_and_user_protocol_is_unchanged(self):
        tracker = StateTracker("codex")
        output, writes = [], []
        transport = None
        def send(data):
            writes.append(data)
            request = json.loads(data)
            reply = json.dumps({"id": request["id"], "result": {"status": "unsubscribed"}}).encode() + b"\n"
            transport.output_bytes(reply[:7])
            transport.output_bytes(reply[7:])
        transport = ProtocolTransport(tracker, send, output.append)
        self.assertEqual(transport.rpc("thread/unsubscribe", {"threadId": "one"})["status"], "unsubscribed")
        self.assertEqual(output, [])
        user_bytes = b'{"id":12,"result":{"value":"unchanged"}}\n'
        transport.output_bytes(user_bytes[:5])
        transport.output_bytes(user_bytes[5:])
        self.assertEqual(b"".join(output), user_bytes)
        self.assertEqual(json.loads(writes[0])["params"]["threadId"], "one")

    def test_rpc_waits_for_original_input_line_boundary(self):
        tracker = StateTracker("codex")
        writes = []
        transport = ProtocolTransport(tracker, writes.append, lambda data: None)
        transport.input(b'{"method":"initialize"')
        errors = []
        def call():
            try:
                transport.rpc("thread/unsubscribe", {"threadId": "one"})
            except ValueError as error:
                errors.append(error)
        thread = threading.Thread(target=call)
        thread.start()
        time.sleep(.03)
        self.assertEqual(writes, [b'{"method":"initialize"'])
        transport.input(b'}\n')
        for _ in range(100):
            if len(writes) == 3:
                break
            time.sleep(.01)
        self.assertEqual(writes[:2], [b'{"method":"initialize"', b'}\n'])
        request = json.loads(writes[2])
        transport.output_bytes(json.dumps({"id": request["id"], "result": {}}).encode() + b"\n")
        thread.join(timeout=2)
        self.assertFalse(thread.is_alive())
        self.assertEqual(errors, [])

    def test_stop_targets_one_codex_thread_and_preserves_shared_host(self):
        with tempfile.TemporaryDirectory() as directory:
            tracker = StateTracker("codex", clock=lambda: 600)
            tracker.observe({"method": "turn/started", "params": {"threadId": "one", "turn": {"id": "turn_one"}}})
            tracker.observe({"method": "turn/started", "params": {"threadId": "two", "turn": {"id": "turn_two"}}})
            calls = []
            class Transport:
                def rpc(self, method, params):
                    calls.append((method, params))
                    return {"status": "unsubscribed"} if method == "thread/unsubscribe" else {}
            class Child:
                pid = os.getpid()
                def terminate(self):
                    raise AssertionError("A shared Codex host must never be killed")
            native = identity(os.getpid())
            controller = StopController(Path(directory), native, tracker, Transport(), Child())
            try:
                request = {**native, "controlToken": controller.token, "chatID": "one",
                           "expectedState": "working", "expectedStateSinceUptime": 600}
                self.assertIn("detached", controller.stop(request))
                self.assertEqual([name for name, _ in calls], ["turn/interrupt", "thread/backgroundTerminals/clean", "thread/unsubscribe"])
                self.assertTrue(all(params["threadId"] == "one" for _, params in calls))
                self.assertEqual(calls[0][1]["turnId"], "turn_one")
                self.assertEqual([c["id"] for c in tracker.snapshot()], ["two"])
                self.assertEqual(tracker.chats["two"]["state"], "working")
                tracker.observe({"method": "turn/completed", "params": {
                    "threadId": "one", "turn": {"status": "interrupted"}}})
                self.assertNotIn("one", tracker.chats)
                for changed in [{"controlToken": "wrong"}, {"startSeconds": 0}, {"expectedState": "finished"}]:
                    with self.assertRaises(ValueError):
                        controller.stop({**request, "chatID": "two", **changed})
                self.assertEqual(len(calls), 3)
                tracker.observe({"id": 23, "method": "thread/resume", "params": {"threadId": "one"}}, outgoing=True)
                tracker.observe({"id": 23, "result": {"thread": {"id": "one", "status": {"type": "idle"}}}})
                self.assertEqual(tracker.chats["one"]["state"], "finished")
            finally:
                controller.close()

    def test_claude_does_not_kill_when_multiple_sessions_or_state_is_unknown(self):
        tracker = StateTracker("claude", clock=lambda: 600)
        tracker.claude_id = "one"
        tracker.set("one", "finished")
        self.assertTrue(tracker.can_stop("one"))
        tracker.set("two", "finished")
        self.assertFalse(tracker.can_stop("one"))
        tracker.chats.pop("two")
        tracker.invalidate()
        self.assertFalse(tracker.can_stop("one"))

    def test_backend_rejection_does_not_remove_chat_or_target_siblings(self):
        with tempfile.TemporaryDirectory() as directory:
            tracker = StateTracker("codex", clock=lambda: 600)
            tracker.set("one", "finished")
            class Transport:
                def rpc(self, method, params):
                    raise ValueError("Backend rejected Stop")
            class Child:
                pid = os.getpid()
            native = identity(os.getpid())
            controller = StopController(Path(directory), native, tracker, Transport(), Child())
            try:
                with self.assertRaises(ValueError):
                    controller.stop({**native, "controlToken": controller.token, "chatID": "one",
                                     "expectedState": "finished", "expectedStateSinceUptime": 600})
                self.assertIn("one", tracker.chats)
            finally:
                controller.close()


class InstallerTests(unittest.TestCase):
    def test_removing_absent_original_properties_preserves_other_preferences(self):
        for source in ['{"a":1,"bridge":"x"}', '{"bridge":"x","a":1}',
                       '{"bridge":"x",}', '{"a":1, /*keep*/ "bridge":"x", //keep\n "b":2}']:
            updated = remove_property(source, "bridge")
            locations, _, _ = spans(updated)
            self.assertNotIn("bridge", locations)
            if '"a"' in source:
                self.assertIn('"a":1', updated)
            if '/*keep*/' in source:
                self.assertIn('/*keep*/', updated)
                self.assertIn('//keep', updated)

    def test_preserves_jsonc_comments_nested_values_and_replaces_only_requested_values(self):
        source = '''{\n // Keep this\n "chatgpt.cliExecutable": null,\n "nested": {"chatgpt.cliExecutable":"untouched",},\n "array": [1,2,], /* keep this too */\n}\n'''
        updated = set_properties(source, {"chatgpt.cliExecutable": "/bridge", "claudeCode.claudeProcessWrapper": "/claude"})
        self.assertIn("// Keep this", updated)
        self.assertIn('"nested": {"chatgpt.cliExecutable":"untouched",}', updated)
        self.assertIn("/* keep this too */", updated)
        loc, _, clean = spans(updated)
        start, end = loc["chatgpt.cliExecutable"]
        self.assertEqual(json.loads(clean[start:end]), "/bridge")

    def test_installs_in_isolated_home_and_generated_launcher_runs(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            codex = home / ".vscode/extensions/openai.chatgpt-test/bin/macos-aarch64/codex"
            codex.parent.mkdir(parents=True)
            codex.write_text("#!/bin/sh\nprintf 'fixture-version\\n'\n")
            codex.chmod(0o700)
            settings = home / "Library/Application Support/Code/User/settings.json"
            settings.parent.mkdir(parents=True)
            settings.write_text('{ // preserved\n "editor.fontSize":14\n}\n')
            values, folder = install(home, enable=True)
            self.assertIn("// preserved", settings.read_text())
            result = subprocess.run([values["chatgpt.cliExecutable"], "--version"], capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, b"fixture-version\n")
            self.assertEqual(len(list(folder.glob("settings-backup-*.jsonc"))), 1)
            old = (folder / "previous-settings.json").read_text()
            install(home, enable=True)
            self.assertEqual((folder / "previous-settings.json").read_text(), old)
            self.assertEqual(len(list(folder.glob("settings-backup-*.jsonc"))), 1)
            disable(home)
            self.assertNotIn("chatgpt.cliExecutable", settings.read_text())
            self.assertIn("// preserved", settings.read_text())
            self.assertFalse((folder / "previous-settings.json").exists())
            disable(home)  # Safe even when already disabled.
            # A new enable/disable cycle restores the preferences from that cycle.
            custom = home / "custom-codex"
            custom.write_text("#!/bin/sh\nexit 0\n")
            custom.chmod(0o700)
            settings.write_text(set_properties(settings.read_text(), {"chatgpt.cliExecutable": str(custom)}))
            install(home, enable=True)
            disable(home)
            locations, _, clean = spans(settings.read_text())
            start, end = locations["chatgpt.cliExecutable"]
            self.assertEqual(json.loads(clean[start:end]), str(custom))


if __name__ == "__main__":
    unittest.main()
