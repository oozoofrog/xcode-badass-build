"""Portable tests for the process admission and CPU pairing in compare-native.py."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("compare_native", Path(__file__).with_name("compare-native.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class NativeComparisonTests(unittest.TestCase):
    def test_refuse_invalid_sampling_intervals_before_launch(self):
        argv = ["compare-native", "--xbb", "xbb", "--sampler", "sampler", "--output", "unused", "--interval-ms"]
        for value in ["0", "-1", "60001"]:
            with self.subTest(value=value), patch("sys.argv", argv + [value]), patch("sys.stderr") as error, \
                    patch.dict(module.os.environ, EYEBUILD_GLOBAL_LOCK_HELD="1"), patch.object(module, "fixture") as fixture:
                with self.assertRaises(SystemExit) as raised:
                    module.main()
                self.assertEqual(raised.exception.code, 2)
                self.assertIn("sampling interval", str(error.write.call_args_list))
                fixture.assert_not_called()

    def test_lock_alias_is_not_outside_activity(self):
        with patch.object(module, "command", side_effect=["used = 1.50M", " 42 0:01.05 eyebuild"]):
            host = module.host()
        sample = dict(wall_seconds=0.1, other_build_seen=False, prior_builds=["xbb/42"])
        self.assertEqual(module.outside_activity(host, sample, host), (False, 0))
        # A compiler appears after ps but before sampling, then exits before ps.
        sample["prior_builds"].append("clang/43")
        self.assertTrue(module.outside_activity(host, sample, host)[0])

    def test_persistent_build_service_and_short_lived_compiler(self):
        service = "SWBBuildService/12"
        before = dict(other_builds={service: 2.0})
        sample = dict(wall_seconds=2, other_build_seen=False, prior_builds=[service])
        check = module.outside_activity
        self.assertFalse(check(before, sample, dict(other_builds={service: 2.03}))[0])
        self.assertTrue(check(before, sample, dict(other_builds={service: 2.08}))[0])
        self.assertTrue(check(before, sample, dict(other_builds={}))[0])
        self.assertTrue(check(before, dict(sample, other_build_seen=True), before)[0])

    def test_xctest_worker_can_be_busy_while_xcodebuild_is_idle(self):
        def snapshot(worker):
            processes = "10 0:02.00 xcodebuild\n11 " + worker + " xctest\n12 0:03.40 Editor"
            with patch.object(module, "command", side_effect=["used = 0M", processes]):
                return module.host()

        before = snapshot("1:10.00")
        sample = dict(wall_seconds=1, other_build_seen=False, prior_builds=list(before["other_builds"]))
        self.assertEqual(module.outside_activity(before, sample, snapshot("1:10.00")), (False, 0))
        self.assertEqual(module.outside_activity(before, sample, snapshot("1:10.40")), (True, 0.40))
        self.assertEqual(set(sample["prior_builds"]), {"xcodebuild/10", "xctest/11"})

    def test_idle_allowance_includes_exact_ps_ticks(self):
        service = "xcodebuild/12"
        before = dict(other_builds={service: 185.00})
        for wall, end, changed, cpu in [
            (0.75, 185.02, False, 0.02),
            (0.75, 185.03, True, 0.03),
            (1.49, 185.03, True, 0.03),
            (1.50, 185.03, False, 0.03),
            (1.50, 185.04, True, 0.04),
        ]:
            with self.subTest(wall=wall, end=end):
                sample = dict(wall_seconds=wall, other_build_seen=False, prior_builds=[service])
                after = dict(other_builds={service: end})
                self.assertEqual(module.outside_activity(before, sample, after), (changed, cpu))

    def test_idle_allowance_is_shared_by_all_persistent_processes(self):
        initial = {"xcodebuild/12": 185.14, "SWBBuildService/43": 72.03}
        before = dict(other_builds=initial)
        sample = dict(wall_seconds=0.5, other_build_seen=False, prior_builds=list(initial))
        final = {"xcodebuild/12": 185.15, "SWBBuildService/43": 72.04}
        after = dict(other_builds=final)
        self.assertEqual(module.outside_activity(before, sample, after), (False, 0.02))
        final["SWBBuildService/43"] = 72.05
        self.assertEqual(module.outside_activity(before, sample, after), (True, 0.03))

    def test_keep_orders_paired_on_pressure_and_cpu_mismatch(self):
        good = dict(step="edit", other_activity=False, max_vm_pressure_level=1,
                    sample_count=30, cpu_accounting_consistent=True, low_cpu_magnitude=False)
        rows = [dict(good, round=n, engine=engine) for n in range(7) for engine in ("xbb", "apple")]
        rows[0]["other_activity"] = True  # warmup
        rows[3]["other_activity"] = True
        rows[4]["max_vm_pressure_level"] = 2
        rows[7]["sample_count"] = 0
        rows[8]["cpu_accounting_consistent"] = False
        rows[11].update(cpu_accounting_consistent=False, low_cpu_magnitude=True)
        self.assertEqual(module.exclusions(rows), [1, 2, 3])
        self.assertEqual(module.cpu_exclusions(rows, "edit"), [4])
        self.assertEqual(module.cpu_exclusions(rows, "restore"), [])


if __name__ == "__main__":
    unittest.main()
