"""Measure add-on footprint and heartbeat CPU: python3 Integrations/Blender/profile.py."""
import sys


def inside_blender():
    import os
    import bpy

    print("RC_BASELINE", os.getpid(), flush=True)
    sys.stdin.readline()
    import importlib.util
    import json
    from pathlib import Path
    import time
    spec = importlib.util.spec_from_file_location("ramcleaner_profile",
                                                Path(__file__).with_name("ramcleaner_activity.py"))
    reporter = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(reporter)
    reporter.register()
    reporter._heartbeat()
    print("RC_LOADED", flush=True)
    sys.stdin.readline()
    try:
        # Deliberately exercise traversal in a larger synthetic scene. These
        # objects are added after the add-on's memory delta is measured.
        for index in range(1_000):
            obj = bpy.data.objects.new(f"Test {index}", None)
            bpy.context.scene.collection.objects.link(obj)
        repeats = 100
        wall_start = time.perf_counter()
        cpu_start = time.process_time()
        for _ in range(repeats):
            reporter._heartbeat()
        cpu = (time.process_time() - cpu_start) / repeats
        wall = (time.perf_counter() - wall_start) / repeats
        report_bytes = (reporter._directory() / f"{os.getpid()}.json").stat().st_size
        print("RC_COST", json.dumps({"blenderVersion": bpy.app.version_string,
            "syntheticObjects": 1_000, "samples": repeats, "statusFileBytes": report_bytes,
            "heartbeatMeanCPUms": cpu * 1_000, "heartbeatMeanWallms": wall * 1_000,
            "estimatedPercentOfOneCoreAtTwoSecondInterval": cpu / 2 * 100}), flush=True)
    finally:
        reporter.unregister()


def measure():
    import json
    from pathlib import Path
    import subprocess
    root = Path(__file__).resolve().parents[2]
    executable = root / "dist/RamCleaner.app/Contents/MacOS/RamCleaner"
    child = subprocess.Popen(["/Applications/Blender.app/Contents/MacOS/Blender", "--background",
        "--factory-startup", "--python-exit-code", "1", "--python", str(Path(__file__).resolve()),
        "--", "--inside-blender"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, text=True)
    baseline = loaded = None
    result = None
    try:
        for line in child.stdout:
            if line.startswith("RC_BASELINE") or line.startswith("RC_LOADED"):
                diagnostic = json.loads(subprocess.check_output([str(executable), "--snapshot"], text=True))
                sample = next(entry["sample"] for entry in diagnostic["processes"]
                              if entry["sample"]["pid"] == child.pid)
                footprint = sample["footprintBytes"]
                if line.startswith("RC_BASELINE"):
                    baseline = footprint
                else:
                    loaded = footprint
                child.stdin.write("continue\n")
                child.stdin.flush()
            elif line.startswith("RC_COST"):
                result = json.loads(line.split(" ", 1)[1])
        assert child.wait(timeout=30) == 0 and result is not None
        result.update(baselineFootprintBytes=baseline, loadedFootprintBytes=loaded,
                      addedFootprintBytes=loaded - baseline)
        output = root / "dist/blender-activity-profile.json"
        output.write_text(json.dumps(result, indent=2) + "\n")
        print(json.dumps(result, indent=2))
    finally:
        if child.poll() is None:
            child.terminate()
            child.wait(timeout=10)


if "--inside-blender" in sys.argv:
    inside_blender()
elif __name__ == "__main__":
    measure()
