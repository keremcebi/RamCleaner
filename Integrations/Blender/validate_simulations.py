"""Disposable live simulation tests: Blender --factory-startup --python this_file."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import traceback

import bpy

storage = tempfile.TemporaryDirectory(prefix="ramcleaner-simulation-tests-")
os.environ["BLENDER_USER_CONFIG"] = str(Path(storage.name) / "config")
Path(os.environ["BLENDER_USER_CONFIG"]).mkdir()
bpy.context.preferences.filepaths.temporary_directory = storage.name
root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ramcleaner_simulation_test",
                                            Path(__file__).with_name("ramcleaner_activity.py"))
reporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reporter)
reporter.register()
events = set()
phase = "start"
deadline = time.monotonic() + 120


def snapshot():
    result = subprocess.run([str(root / "dist/RamCleaner.app/Contents/MacOS/RamCleaner"), "--snapshot"],
                            capture_output=True, text=True, check=True, timeout=20)
    return next(entry for entry in json.loads(result.stdout)["processes"]
                if entry["sample"]["pid"] == os.getpid())["blenderActivity"]["task"]


def check(task):
    actual = snapshot()
    assert actual == task, (task, actual)
    events.add(task)


def observe(*args):
    task = reporter._simulation_task()
    if task is not None and task != "unknown" and task not in events:
        # The reporter's handler precedes this observer in the callback list.
        check(task)


bpy.app.handlers.frame_change_post.append(observe)


def reset_scene():
    bpy.ops.object.select_all(action="SELECT")
    bpy.ops.object.delete(use_global=False)
    scene = bpy.context.scene
    scene.frame_start = 1
    scene.frame_end = 8
    scene.frame_set(1)
    return scene


def cloth():
    reset_scene()
    bpy.ops.mesh.primitive_grid_add(x_subdivisions=8, y_subdivisions=8, size=2)
    obj = bpy.context.object
    modifier = obj.modifiers.new("Test cloth", "CLOTH")
    modifier.settings.quality = 2
    cache = modifier.point_cache
    cache.frame_start = 1
    cache.frame_end = 8
    with bpy.context.temp_override(point_cache=cache):
        assert bpy.ops.ptcache.bake(bake=True) == {"FINISHED"}
    assert cache.is_baked and not cache.is_baking
    assert "clothBaking" in events, events
    reporter._heartbeat()
    check("ready")


def soft_body():
    reset_scene()
    bpy.ops.mesh.primitive_cube_add()
    modifier = bpy.context.object.modifiers.new("Test soft body", "SOFT_BODY")
    cache = modifier.point_cache
    cache.frame_start = 1
    cache.frame_end = 8
    with bpy.context.temp_override(point_cache=cache):
        assert bpy.ops.ptcache.bake(bake=True) == {"FINISHED"}
    assert cache.is_baked and not cache.is_baking
    assert "simulationBaking" in events, events
    reporter._heartbeat()
    check("ready")


def fluid():
    reset_scene()
    bpy.ops.mesh.primitive_cube_add(size=4)
    domain_object = bpy.context.object
    modifier = domain_object.modifiers.new("Test fluid", "FLUID")
    modifier.fluid_type = "DOMAIN"
    domain = modifier.domain_settings
    domain.domain_type = "GAS"
    domain.resolution_max = 16
    domain.cache_type = "MODULAR"
    domain.cache_directory = str(Path(storage.name) / "fluid")
    domain.cache_frame_start = 1
    domain.cache_frame_end = 8
    bpy.ops.mesh.primitive_cube_add(size=0.5)
    emitter = bpy.context.object.modifiers.new("Test smoke", "FLUID")
    emitter.fluid_type = "FLOW"
    emitter.flow_settings.flow_type = "SMOKE"
    emitter.flow_settings.flow_behavior = "INFLOW"
    bpy.context.view_layer.objects.active = domain_object
    domain_object.select_set(True)
    assert bpy.ops.fluid.bake_data("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
    return domain


def geometry_nodes(cancel=False):
    scene = reset_scene()
    scene.frame_end = 2_000 if cancel else 100
    bpy.ops.mesh.primitive_cube_add()
    obj = bpy.context.object
    group = bpy.data.node_groups.new("Test simulation", "GeometryNodeTree")
    group.interface.new_socket(name="Geometry", in_out="INPUT", socket_type="NodeSocketGeometry")
    group.interface.new_socket(name="Geometry", in_out="OUTPUT", socket_type="NodeSocketGeometry")
    group_input = group.nodes.new("NodeGroupInput")
    group_output = group.nodes.new("NodeGroupOutput")
    simulation_input = group.nodes.new("GeometryNodeSimulationInput")
    simulation_output = group.nodes.new("GeometryNodeSimulationOutput")
    simulation_input.pair_with_output(simulation_output)
    group.links.new(group_input.outputs["Geometry"], simulation_input.inputs["Geometry"])
    group.links.new(simulation_input.outputs["Geometry"], simulation_output.inputs["Geometry"])
    group.links.new(simulation_output.outputs["Geometry"], group_output.inputs["Geometry"])
    modifier = obj.modifiers.new("Test Geometry Nodes", "NODES")
    modifier.node_group = group
    modifier.bake_target = "PACKED"
    bpy.context.view_layer.update()
    assert bpy.ops.object.simulation_nodes_cache_bake("INVOKE_DEFAULT", selected=True) == {"RUNNING_MODAL"}
    reporter._heartbeat()
    check("geometryNodesBaking")
    if cancel:
        bpy.context.window.event_simulate(type="ESC", value="PRESS")
        bpy.context.window.event_simulate(type="ESC", value="RELEASE")


domain = None


def advance():
    global phase, domain
    try:
        assert time.monotonic() < deadline, ("Timed out", phase, events)
        if phase == "start":
            cloth()
            soft_body()
            phase = "fluid"
            domain = fluid()
        elif phase == "fluid":
            reporter._heartbeat()
            task = reporter._simulation_task()
            if task == "fluidBaking" and task not in events:
                check(task)
            if domain.has_cache_baked_data and reporter._task() == "ready":
                assert "fluidBaking" in events, events
                check("ready")
                phase = "geometry"
                geometry_nodes()
        elif phase == "geometry":
            reporter._heartbeat()
            if reporter._task() == "ready":
                check("ready")
                phase = "cancel"
                geometry_nodes(cancel=True)
        elif phase == "cancel":
            reporter._heartbeat()
            if reporter._task() == "ready":
                check("ready")
                reporter.unregister()
                print("RamCleaner live simulation integration passed: cloth, soft-body physics, fluid, Geometry Nodes, completion, cancellation.", flush=True)
                bpy.ops.wm.quit_blender()
                return None
        return 0.2
    except Exception:
        traceback.print_exc()
        reporter.unregister()
        os._exit(1)


bpy.app.timers.register(advance, first_interval=2.0)
