"""Disposable interactive job test: Blender --factory-startup --python this_file."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import traceback

import bpy

test_storage = tempfile.TemporaryDirectory(prefix="ramcleaner-blender-validation-")
os.environ["BLENDER_USER_CONFIG"] = str(Path(test_storage.name) / "config")
Path(os.environ["BLENDER_USER_CONFIG"]).mkdir()
bpy.context.preferences.filepaths.temporary_directory = test_storage.name

root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ramcleaner_activity_test",
                                            Path(__file__).with_name("ramcleaner_activity.py"))
reporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reporter)
reporter.register()
events = []
phase = "start"
deadline = time.monotonic() + 90


def snapshot():
    result = subprocess.run([str(root / "dist/RamCleaner.app/Contents/MacOS/RamCleaner"), "--snapshot"],
                            capture_output=True, text=True, check=True, timeout=20)
    return next(entry for entry in json.loads(result.stdout)["processes"]
                if entry["sample"]["pid"] == os.getpid())


def expect(task):
    entry = snapshot()
    assert entry["blenderActivity"]["task"] == task, entry
    events.append(task)


def rendering(*args):
    expect("rendering")


def baking(*args):
    expect("baking")


bpy.app.handlers.render_init.append(rendering)
bpy.app.handlers.object_bake_pre.append(baking)


def advance():
    global phase
    try:
        assert time.monotonic() < deadline, ("Timed out", phase, events)
        if phase == "start":
            expect("ready")
            scene = bpy.context.scene
            scene.render.engine = "CYCLES"
            scene.cycles.device = "CPU"
            scene.cycles.samples = 1
            scene.cycles.use_denoising = False
            scene.render.resolution_x = 16
            scene.render.resolution_y = 16
            scene.render.resolution_percentage = 100
            scene.render.use_compositing = False
            cube = bpy.data.objects.get("Cube")
            bpy.ops.object.select_all(action="DESELECT")
            cube.select_set(True)
            bpy.context.view_layer.objects.active = cube
            material = bpy.data.materials.new("RamCleaner test")
            cube.data.materials.clear()
            cube.data.materials.append(material)
            image = bpy.data.images.new("RamCleaner test bake", width=16, height=16)
            target = material.node_tree.nodes.new("ShaderNodeTexImage")
            target.image = image
            material.node_tree.nodes.active = target
            phase = "bake"
            assert bpy.ops.object.bake("INVOKE_DEFAULT", type="NORMAL") == {"RUNNING_MODAL"}
        elif phase == "bake" and "baking" in events and reporter._task() == "ready":
            reporter._heartbeat()
            expect("ready")
            phase = "render"
            assert bpy.ops.render.render("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        elif phase == "render" and "rendering" in events and reporter._task() == "ready":
            reporter._heartbeat()
            expect("ready")
            with tempfile.TemporaryDirectory(prefix="ramcleaner-blender-test-") as folder:
                bpy.ops.wm.save_as_mainfile(filepath=str(Path(folder) / "test.blend"))
                reporter._heartbeat()
                assert snapshot()["blenderActivity"]["unsavedChanges"] is False
                bpy.data.objects["Cube"].location.x += 1
                bpy.ops.object.transform_apply(location=True, rotation=False, scale=False)
                bpy.ops.ed.undo_push(message="RamCleaner dirty-state test")
                reporter._heartbeat()
                assert snapshot()["blenderActivity"]["unsavedChanges"] is True
            reporter.unregister()
            expect("unavailable")
            print("RamCleaner interactive integration passed: baking, rendering, completion, unsaved changes, disconnect.", flush=True)
            bpy.ops.wm.quit_blender()
            return None
        return 0.5
    except Exception:
        traceback.print_exc()
        reporter.unregister()
        os._exit(1)


bpy.app.timers.register(advance, first_interval=2.0)
