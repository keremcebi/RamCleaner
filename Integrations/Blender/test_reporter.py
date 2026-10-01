"""Run with python3 -m unittest discover -s Integrations/Blender -p 'test_*.py'."""
import importlib.util
from pathlib import Path
import sys
from types import ModuleType, SimpleNamespace as NS
import unittest
from unittest.mock import patch


def cache(baking=False, baked=False, slots=()):
    return NS(is_baking=baking, is_baked=baked, point_caches=slots)


def object_with(*modifiers, particles=()):
    return NS(modifiers=modifiers, particle_systems=particles)


class ReporterTests(unittest.TestCase):
    def setUp(self):
        bpy = ModuleType("bpy")
        app = ModuleType("bpy.app")
        handlers = ModuleType("bpy.app.handlers")
        handlers.persistent = lambda callback: callback
        app.handlers = handlers
        app.is_job_running = lambda job: False
        app.background = False
        bpy.app = app
        bpy.data = NS(objects=[], scenes=[], window_managers=[], is_dirty=False)
        spec = importlib.util.spec_from_file_location("reporter_test", Path(__file__).with_name("ramcleaner_activity.py"))
        self.reporter = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {"bpy": bpy, "bpy.app": app, "bpy.app.handlers": handlers}):
            spec.loader.exec_module(self.reporter)
        self.bpy = bpy

    def testFluidDomainIsBusyUntilRuntimeFlagClears(self):
        domain = NS(is_cache_baking_any=True)
        self.bpy.data.objects = [object_with(NS(type="FLUID", domain_settings=domain))]
        self.assertEqual(self.reporter._task(), "fluidBaking")
        domain.is_cache_baking_any = False
        domain.has_cache_baked_data = True
        self.assertEqual(self.reporter._task(), "ready")

    def testClothFindsBakingInInactiveCacheSlots(self):
        slot = cache(baking=True)
        active = cache(slots=[slot])
        self.bpy.data.objects = [object_with(NS(type="CLOTH", point_cache=active))]
        self.assertEqual(self.reporter._task(), "clothBaking")
        slot.is_baking = False
        slot.is_baked = True
        self.assertEqual(self.reporter._task(), "ready")

    def testSoftBodyParticlesDynamicPaintAndRigidBodyCaches(self):
        fixtures = [
            ([object_with(NS(type="SOFT_BODY", point_cache=cache(True)))], []),
            ([object_with(particles=[NS(point_cache=cache(True))])], []),
            ([object_with(NS(type="DYNAMIC_PAINT", canvas_settings=NS(
                canvas_surfaces=[NS(point_cache=cache(True))])))], []),
            ([], [NS(rigidbody_world=NS(point_cache=cache(True)))])]
        for objects, scenes in fixtures:
            with self.subTest(objects=objects, scenes=scenes):
                self.bpy.data.objects = objects
                self.bpy.data.scenes = scenes
                self.assertEqual(self.reporter._task(), "simulationBaking")

    def testLiveModalOperatorsCoverGeometryAndFluidPhasesAndPhysics(self):
        operators = {identifier: "fluidBaking" for identifier in self.reporter._FLUID_OPERATORS}
        operators.update({identifier: "geometryNodesBaking" for identifier in self.reporter._GEOMETRY_OPERATORS})
        operators.update({"PTCACHE_OT_bake": "simulationBaking", "PTCACHE_OT_bake_all": "simulationBaking"})
        for identifier, expected in operators.items():
            with self.subTest(identifier=identifier):
                window = NS(modal_operators=[NS(bl_idname=identifier, bl_rna=NS(identifier="Operator"))])
                self.bpy.data.window_managers = [NS(windows=[]), NS(windows=[window])]
                self.assertEqual(self.reporter._task(), expected)
                window.modal_operators.clear()
                self.assertEqual(self.reporter._task(), "ready")

    def testFinishedOperatorHistoryAndBakedCacheDoNotMeanBusy(self):
        self.bpy.data.objects = [object_with(NS(type="CLOTH", point_cache=cache(baked=True)))]
        self.bpy.data.window_managers = [NS(windows=[NS(modal_operators=[])],
            operators=[NS(bl_rna=NS(identifier="OBJECT_OT_simulation_nodes_cache_bake"))])]
        self.assertEqual(self.reporter._task(), "ready")

    def testRestrictedOrUnsupportedCacheStateCannotAdvertiseReadiness(self):
        self.bpy.data = NS(is_dirty=False)
        self.assertEqual(self.reporter._task(), "unknown")
        self.bpy.data = NS(objects=[object_with(NS(type="CLOTH", point_cache=NS()))],
                           scenes=[], window_managers=[], is_dirty=False)
        self.assertEqual(self.reporter._task(), "unknown")

    def testBackgroundSessionsStillProtectUnobservableSynchronousWork(self):
        self.bpy.app.background = True
        self.assertEqual(self.reporter._task(), "unknown")
        self.bpy.data.objects = [object_with(NS(type="CLOTH", point_cache=cache(True)))]
        self.assertEqual(self.reporter._task(), "clothBaking")

    def testFrameCallbacksPublishStartCompletionAndThrottleProgress(self):
        current = cache(True)
        self.bpy.data.objects = [object_with(NS(type="CLOTH", point_cache=current))]
        with patch.object(self.reporter, "_publish") as publish, \
                patch.object(self.reporter.time, "monotonic", side_effect=[10.0, 10.1, 12.1, 14.2]):
            self.reporter._simulation_progress()
            self.reporter._simulation_progress()
            self.reporter._simulation_progress()
            current.is_baking = False
            self.reporter._simulation_progress()
        self.assertEqual([call.args for call in publish.call_args_list], [("clothBaking",), ("clothBaking",), (None,)])

    def testActiveBakeFramesSkipScanningUntilNextPoll(self):
        self.reporter._last_simulation_task = "clothBaking"
        self.reporter._last_progress_publish = 10.0
        with patch.object(self.reporter, "_simulation_task") as scan, \
                patch.object(self.reporter.time, "monotonic", return_value=10.1):
            self.reporter._simulation_progress()
            scan.assert_not_called()

    def testRenderFramesDoNotScanPhysicsCaches(self):
        self.reporter._render_active = True
        with patch.object(self.reporter, "_simulation_task") as scan:
            self.reporter._simulation_progress()
            scan.assert_not_called()

    def testHeartbeatCompletionResetsThrottleBeforeAnotherBake(self):
        self.reporter._last_simulation_task = "clothBaking"
        self.reporter._last_progress_publish = 10.0
        with patch.object(self.reporter, "_publish", return_value="ready"):
            self.reporter._heartbeat()
        self.assertIsNone(self.reporter._last_simulation_task)
        with patch.object(self.reporter, "_simulation_task", return_value="clothBaking"), \
                patch.object(self.reporter, "_publish") as publish:
            self.reporter._simulation_progress()
            publish.assert_called_once_with("clothBaking")

    def testMissingModalAPIWithGeometryNodesAndUnknownLockedJobsStayProtected(self):
        self.bpy.data.objects = [object_with(NS(type="NODES"))]
        self.bpy.data.window_managers = [NS(windows=[NS()])]
        self.assertEqual(self.reporter._task(), "unknown")
        self.bpy.data.objects = []
        self.bpy.data.window_managers = [NS(windows=[], is_interface_locked=True)]
        self.assertEqual(self.reporter._task(), "unknown")
        self.bpy.app.is_job_running = lambda job: job == "RENDER"
        self.assertEqual(self.reporter._task(), "rendering")


if __name__ == "__main__":
    unittest.main()
