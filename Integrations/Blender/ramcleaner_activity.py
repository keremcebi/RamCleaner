"""Local task reporter for RamCleaner. No scene contents or filenames are sent."""

bl_info = {
    "name": "RamCleaner Activity",
    "author": "RamCleaner",
    "version": (1, 1, 0),
    "blender": (3, 3, 0),
    "description": "Report baking, rendering and unsaved changes to RamCleaner locally",
    "category": "System",
}

import atexit
import ctypes
import json
import os
from pathlib import Path
import tempfile
import time

import bpy
from bpy.app.handlers import persistent

_identity = None
_render_active = False
_bake_active = False
_last_error = None
_last_simulation_task = None
_last_progress_publish = 0.0

_FLUID_OPERATORS = {
    "FLUID_OT_bake_all", "FLUID_OT_bake_data", "FLUID_OT_bake_noise",
    "FLUID_OT_bake_mesh", "FLUID_OT_bake_particles", "FLUID_OT_bake_guides",
}
_GEOMETRY_OPERATORS = {
    "OBJECT_OT_simulation_nodes_cache_bake", "OBJECT_OT_geometry_node_bake_single",
}
_SIMULATION_TASKS = {"fluidBaking", "clothBaking", "simulationBaking", "geometryNodesBaking"}


def _cache_is_baking(cache):
    if cache is None:
        return False
    if cache.is_baking:
        return True
    # Physics caches can contain multiple slots; inspect inactive slots as well.
    return any(getattr(item, "point_cache", item).is_baking for item in cache.point_caches)


def _simulation_task():
    """Read runtime flags only. A completed cache is not an active bake."""
    try:
        objects = bpy.data.objects
        scenes = bpy.data.scenes
        managers = bpy.data.window_managers
        cloth = physics = geometry = False
        for obj in objects:
            for modifier in obj.modifiers:
                if modifier.type == "FLUID":
                    domain = modifier.domain_settings
                    if domain is not None and domain.is_cache_baking_any:
                        return "fluidBaking"
                elif modifier.type == "CLOTH":
                    cloth |= _cache_is_baking(modifier.point_cache)
                elif modifier.type == "SOFT_BODY":
                    physics |= _cache_is_baking(modifier.point_cache)
                elif modifier.type == "DYNAMIC_PAINT" and modifier.canvas_settings is not None:
                    physics |= any(_cache_is_baking(surface.point_cache)
                                   for surface in modifier.canvas_settings.canvas_surfaces)
                elif modifier.type == "NODES":
                    geometry = True
            for particles in obj.particle_systems:
                physics |= _cache_is_baking(particles.point_cache)
        for scene in scenes:
            world = scene.rigidbody_world
            if world is not None:
                physics |= _cache_is_baking(world.point_cache)
        if cloth:
            return "clothBaking"
        if physics:
            return "simulationBaking"
        # These operators remain in the window's live list until completion/cancellation.
        # Operator history is deliberately not used: it includes finished jobs.
        for manager in managers:
            for window in manager.windows:
                operators = getattr(window, "modal_operators", None)
                if operators is None:
                    if geometry:
                        return "unknown"
                    continue
                for operator in operators:
                    # Window.modal_operators exposes generic Operator RNA; bl_idname
                    # carries the actual operation (e.g. OBJECT_OT_*).
                    identifier = operator.bl_idname
                    if identifier in _FLUID_OPERATORS:
                        return "fluidBaking"
                    if identifier in _GEOMETRY_OPERATORS:
                        return "geometryNodesBaking"
                    if identifier in {"PTCACHE_OT_bake", "PTCACHE_OT_bake_all"}:
                        return "simulationBaking"
        return None
    except (AttributeError, ReferenceError, TypeError, RuntimeError):
        # Restricted startup data, deleted modifiers and unsupported APIs cannot prove readiness.
        return "unknown"


class _BSDInfo(ctypes.Structure):
    # macOS proc_bsdinfo, from sys/proc_info.h (MAXCOMLEN = 16).
    _fields_ = (
        [(name, ctypes.c_uint32) for name in (
            "flags", "status", "xstatus", "pid", "ppid", "uid", "gid",
            "ruid", "rgid", "svuid", "svgid", "reserved")]
        + [("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)]
        + [(name, ctypes.c_uint32) for name in (
            "nfiles", "pgid", "jobc", "tdev", "tpgid")]
        + [("nice", ctypes.c_int32), ("seconds", ctypes.c_uint64),
           ("microseconds", ctypes.c_uint64)]
    )


def _process_identity():
    lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    lib.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64,
                                ctypes.c_void_p, ctypes.c_int]
    lib.proc_pidinfo.restype = ctypes.c_int
    lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    lib.proc_pidpath.restype = ctypes.c_int
    pid = os.getpid()
    info = _BSDInfo()
    if lib.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info):
        raise OSError("Cannot read Blender's native process identity")
    path = ctypes.create_string_buffer(4096)
    if lib.proc_pidpath(pid, path, len(path)) <= 0 or info.seconds == 0:
        raise OSError("Cannot read Blender's executable path")
    return {"pid": pid, "startSeconds": info.seconds,
            "startMicroseconds": info.microseconds, "path": os.fsdecode(path.value)}


def _directory():
    return Path.home() / "Library/Application Support/RamCleaner/Blender"


def _task():
    # Read Blender's actual job state; counters cannot distinguish these operations.
    try:
        baking = bpy.app.is_job_running("OBJECT_BAKE")
        rendering = bpy.app.is_job_running("RENDER")
        preview = bpy.app.is_job_running("RENDER_PREVIEW")
    except (AttributeError, TypeError, ValueError, RuntimeError):
        return "unknown"
    if baking or _bake_active:
        return "baking"
    simulation = _simulation_task()
    if simulation is not None:
        return simulation
    if rendering or _render_active:
        return "rendering"
    if preview:
        return "previewing"
    if any(getattr(manager, "is_interface_locked", False) for manager in bpy.data.window_managers):
        return "unknown"
    # Background scripts can execute synchronous bakes without job events.
    # They must never advertise readiness just because Blender has no WM job.
    if bpy.app.background:
        return "unknown"
    return "ready"


def _publish(task=None):
    global _identity, _last_error
    temporary = None
    try:
        if _identity is None:
            _identity = _process_identity()
        folder = _directory()
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Blender restricts access to data while enabling add-ons at startup.
        # Publish a protected state until the scene becomes readable.
        dirty = getattr(bpy.data, "is_dirty", None)
        state = task if task is not None else _task()
        # Version 2 certifies that simulation states are checked. Older reporters
        # must not authorize cleanup in a reader expecting this coverage.
        report = dict(_identity, version=2, uptime=time.monotonic(),
                      task=state if dirty is not None else "unknown",
                      unsavedChanges=bool(dirty) if dirty is not None else True)
        # Readers see either the previous full report or the next full report.
        fd, temporary = tempfile.mkstemp(prefix=f".{os.getpid()}-", dir=folder)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(report, stream, separators=(",", ":"))
        os.replace(temporary, folder / f"{os.getpid()}.json")
        _last_error = None
        return report["task"]
    except Exception as error:
        message = str(error)
        if message != _last_error:
            print(f"RamCleaner Activity: {message}")
        _last_error = message
    finally:
        if temporary is not None:
            try:
                os.unlink(temporary)
            except FileNotFoundError:
                pass


def _heartbeat():
    global _last_simulation_task, _last_progress_publish
    task = _publish()
    _last_simulation_task = task if task in _SIMULATION_TASKS else None
    _last_progress_publish = time.monotonic() if _last_simulation_task is not None else 0.0
    return 2.0


@persistent
def _simulation_progress(*args):
    global _last_simulation_task, _last_progress_publish
    now = time.monotonic()
    # Rendering/object-bake callbacks already keep these jobs protected.
    if _render_active or _bake_active:
        return
    # A known active bake stays protected between polls; avoid rescanning and
    # writing for every simulated frame. The heartbeat confirms completion.
    if _last_simulation_task in _SIMULATION_TASKS and now - _last_progress_publish < 2.0:
        return
    task = _simulation_task()
    if task is not None or _last_simulation_task is not None:
        if task != _last_simulation_task or now - _last_progress_publish >= 2.0:
            _publish(task)
            _last_progress_publish = now
    _last_simulation_task = task


@persistent
def _render_start(*args):
    global _render_active
    _render_active = True
    _publish("rendering")


@persistent
def _render_end(*args):
    global _render_active
    _render_active = False
    # Stay conservative until the next heartbeat confirms the job has ended.
    _publish("unknown")


@persistent
def _bake_start(*args):
    global _bake_active
    _bake_active = True
    _publish("baking")


@persistent
def _bake_end(*args):
    global _bake_active
    _bake_active = False
    _publish("unknown")


@persistent
def _load_start(*args):
    _publish("unknown")


@persistent
def _load_end(*args):
    global _render_active, _bake_active, _last_simulation_task
    _render_active = _bake_active = False
    _last_simulation_task = None
    _publish()


_HANDLERS = (
    ("render_init", _render_start), ("render_complete", _render_end),
    ("render_cancel", _render_end), ("object_bake_pre", _bake_start),
    ("object_bake_complete", _bake_end), ("object_bake_cancel", _bake_end),
    ("load_pre", _load_start), ("load_post", _load_end),
    ("frame_change_pre", _simulation_progress), ("frame_change_post", _simulation_progress),
)


def _remove_report():
    try:
        (_directory() / f"{os.getpid()}.json").unlink(missing_ok=True)
    except OSError:
        pass


def register():
    for name, callback in _HANDLERS:
        handlers = getattr(bpy.app.handlers, name, None)
        if handlers is not None and callback not in handlers:
            handlers.append(callback)
    if not bpy.app.timers.is_registered(_heartbeat):
        bpy.app.timers.register(_heartbeat, first_interval=2.0, persistent=True)
    atexit.register(_remove_report)
    _publish()


def unregister():
    global _identity, _render_active, _bake_active, _last_simulation_task, _last_progress_publish
    if bpy.app.timers.is_registered(_heartbeat):
        bpy.app.timers.unregister(_heartbeat)
    for name, callback in _HANDLERS:
        handlers = getattr(bpy.app.handlers, name, [])
        if callback in handlers:
            handlers.remove(callback)
    atexit.unregister(_remove_report)
    _remove_report()
    _identity = None
    _render_active = _bake_active = False
    _last_simulation_task = None
    _last_progress_publish = 0.0
