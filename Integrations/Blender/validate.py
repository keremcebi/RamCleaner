"""Real Blender job/bridge check; use --background --factory-startup --python."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile

import bpy

# Keep scene-save history and recovery files out of the user's Blender configuration.
test_storage = tempfile.TemporaryDirectory(prefix="ramcleaner-blender-validation-")
os.environ["BLENDER_USER_CONFIG"] = str(Path(test_storage.name) / "config")
Path(os.environ["BLENDER_USER_CONFIG"]).mkdir()
bpy.context.preferences.filepaths.temporary_directory = test_storage.name

root = Path(__file__).resolve().parents[2]
source = Path(__file__).with_name("ramcleaner_activity.py")
spec = importlib.util.spec_from_file_location("ramcleaner_activity_test", source)
reporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reporter)
reporter.register()
events = []


def snapshot():
    result = subprocess.run([str(root / "dist/RamCleaner.app/Contents/MacOS/RamCleaner"), "--snapshot"],
                            capture_output=True, text=True, check=True, timeout=20)
    entries = json.loads(result.stdout)["processes"]
    return next(entry for entry in entries if entry["sample"]["pid"] == os.getpid())


def expect(task):
    entry = snapshot()
    assert entry["blenderActivity"]["task"] == task, entry
    events.append(task)


def rendering(*args):
    expect("rendering")


def baking(*args):
    expect("baking")


try:
    expect("unknown")
    # Real synchronous operators must report work even while timers cannot run.
    bpy.app.handlers.render_init.append(rendering)
    bpy.app.handlers.object_bake_pre.append(baking)
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = 1
    scene.render.resolution_x = 16
    scene.render.resolution_y = 16
    scene.render.resolution_percentage = 100
    scene.render.use_compositing = False
    scene.cycles.use_denoising = False
    bpy.ops.render.render()
    assert "rendering" in events, events
    expect("unknown")
    reporter._heartbeat()
    expect("unknown")

    cube = bpy.data.objects.get("Cube")
    bpy.ops.object.select_all(action="DESELECT")
    cube.select_set(True)
    bpy.context.view_layer.objects.active = cube
    material = bpy.data.materials.new("RamCleaner test")
    material.use_nodes = True
    cube.data.materials.clear()
    cube.data.materials.append(material)
    image = bpy.data.images.new("RamCleaner test bake", width=16, height=16)
    target = material.node_tree.nodes.new("ShaderNodeTexImage")
    target.image = image
    material.node_tree.nodes.active = target
    bpy.ops.object.bake(type="NORMAL")
    # Background synchronous baking does not emit object_bake_pre; it stays protected.
    expect("unknown")
    reporter._heartbeat()
    expect("unknown")
    # Save only a disposable scene so dirty-state reporting can be checked.
    with tempfile.TemporaryDirectory(prefix="ramcleaner-blender-test-") as folder:
        bpy.ops.wm.save_as_mainfile(filepath=str(Path(folder) / "test.blend"))
        reporter._heartbeat()
        assert snapshot()["blenderActivity"]["unsavedChanges"] is False
        cube.location.x += 1
        bpy.ops.object.transform_apply(location=True, rotation=False, scale=False)
        bpy.ops.ed.undo_push(message="RamCleaner dirty-state test")
        reporter._heartbeat()
        assert snapshot()["blenderActivity"]["unsavedChanges"] is True
    reporter.unregister()
    expect("unavailable")
    print("RamCleaner background integration passed: render, conservative synchronous bake, unsaved changes, disconnect.")
finally:
    for name, callback in [("render_init", rendering), ("object_bake_pre", baking)]:
        handlers = getattr(bpy.app.handlers, name)
        if callback in handlers:
            handlers.remove(callback)
    reporter.unregister()
