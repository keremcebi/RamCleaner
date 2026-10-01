#!/usr/bin/env python3
"""Check the native reader/UI with disposable workers, without real conversations."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import time

from bridge import identity, publish, StateTracker, StopController, uptime


def validate(app, directory, folder, provider, preview=None, exercise_stop=False):
    binary = folder / provider
    source = folder / 'fixture.c'
    source.write_text('#include <unistd.h>\nint main(void) { sleep(45); return 0; }\n')
    subprocess.run(['/usr/bin/cc', str(source), '-o', str(binary)], check=True,
                   capture_output=True, timeout=30)
    child = subprocess.Popen([str(binary)])
    process, controller = None, None
    done = threading.Event()
    workers = []
    calls = []

    class FixtureTransport:
        def rpc(self, method, params):
            calls.append((method, params))
            return {'status': 'unsubscribed'} if method == 'thread/unsubscribe' else {}

    try:
        for _ in range(100):
            try:
                process = identity(child.pid)
            except OSError:
                if child.poll() is not None:
                    raise RuntimeError('Native fixture exited before it could be sampled')
                time.sleep(.01)
                continue
            if process['path'] == str(binary.resolve()):
                break
            time.sleep(.01)
        assert process['path'] == str(binary.resolve())
        tracker = StateTracker(provider)
        tracker.set('fixture_finished', 'finished')
        tracker.chats['fixture_finished']['stateSinceUptime'] = uptime() - 180
        if provider == 'codex':
            tracker.set('fixture_working', 'working')
            tracker.turns['fixture_working'] = 'fixture_turn'
        else:
            tracker.claude_id = 'fixture_finished'
        controller = StopController(directory, process, tracker, FixtureTransport(), child)
        def heartbeat():
            while not done.is_set():
                publish(directory, process, tracker, controller.token)
                done.wait(.5)
        publish(directory, process, tracker, controller.token)
        for target, args in [(heartbeat, ()), (controller.serve, (done,))]:
            worker = threading.Thread(target=target, args=args, daemon=True)
            worker.start()
            workers.append(worker)
        result = subprocess.run([app, '--snapshot'], capture_output=True, timeout=20, check=True)
        rows = json.loads(result.stdout)['processes']
        entry = next(row for row in rows if row['sample']['pid'] == child.pid)
        assert entry['agentActivity']['connected']
        assert entry['agentActivity']['hostPID'] == child.pid
        assert entry['agentActivity']['controlToken'] == controller.token
        assert all(c['canStop'] for c in entry['agentActivity']['chats'])
        if preview:
            subprocess.run([app, '--smoke-test', '--preview-tab', 'chats', '--preview-image', str(Path(preview).resolve())],
                           timeout=20, check=True)
        if exercise_stop:
            subprocess.run([app, '--smoke-test', '--smoke-stop-chat', str(child.pid), 'fixture_finished'],
                           timeout=35, check=True)
            if provider == 'codex':
                assert child.poll() is None, 'Shared Codex host was killed'
                assert tracker.chats['fixture_working']['state'] == 'working', 'Sibling chat changed'
                assert 'fixture_finished' not in tracker.chats
                assert [m for m, _ in calls] == ['thread/backgroundTerminals/clean', 'thread/unsubscribe']
                assert all(p['threadId'] == 'fixture_finished' for _, p in calls)
            else:
                assert child.poll() is not None, 'Claude fixture worker did not exit'
        print(provider + ': native reader' + (' and per-chat Stop button' if exercise_stop else '') + ' validated; no real chats changed.')
    finally:
        done.set()
        for worker in workers:
            worker.join(timeout=2)
        if controller:
            controller.close()
        if child.poll() is None:
            child.terminate()
        child.wait(timeout=5)
        if process:
            (directory / (str(process['pid']) + '.json')).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--app', default='dist/RamCleaner.app/Contents/MacOS/RamCleaner')
    parser.add_argument('--preview')
    parser.add_argument('--exercise-stop', action='store_true', help='Click Stop only for this script\'s disposable native fixtures')
    args = parser.parse_args()
    app = str(Path(args.app).resolve())
    directory = Path.home() / 'Library/Application Support/RamCleaner/Agents'
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='ramcleaner-agent-fixture-') as folder:
        validate(app, directory, Path(folder), 'codex', args.preview, args.exercise_stop)
        if args.exercise_stop:
            validate(app, directory, Path(folder), 'claude', exercise_stop=True)


if __name__ == '__main__':
    main()
