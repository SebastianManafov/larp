import csv
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from compare_ab import compare, frames, telemetry, write_markdown


def capture(include_second_chain=False):
    output = io.StringIO()
    writer = csv.writer(output)
    writer.writerow(["ProcessID", "SwapChainAddress", "QPCTime", "Dropped", "msUntilDisplayed"])
    for stamp in range(0, 5000, 100):
        writer.writerow([42, "0xAA", stamp, int(stamp % 400 == 0), 10])
        writer.writerow([100, "0xZZ", stamp, 0, 1])
        if include_second_chain:
            writer.writerow([42, "0xBB", stamp, 0, 1])
    return output.getvalue()


def sample(stamp):
    return {
        "cpu_qpc": stamp, "cpu_seconds": stamp / 500, "working_set_bytes": 1000 + stamp,
        "private_bytes": 2000, "gpu_qpc": stamp, "power_w": "120.0",
        "temperature_c": "64", "utilization_pct": "70", "fan_pct": "[N/A]",
    }


class BenchmarkComparison(unittest.TestCase):
    def test_rendered_and_displayed_use_distinct_qpc_intervals(self):
        result = frames(capture(), 42, 1000, 4000, 1000)
        self.assertEqual(result["rendered_frames"], 30)
        self.assertEqual(result["displayed_frames"], 23)
        self.assertEqual(result["rendered_fps"], 10)
        self.assertEqual(result["displayed_p99_9_ms"], 200)
        self.assertEqual(result["rendered_p95_ms"], 100)

    def test_ambiguous_swap_chain_and_short_trace_fail(self):
        with self.assertRaisesRegex(ValueError, "multiple active swap chains"):
            frames(capture(True), 42, 1000, 4000, 1000)
        with self.assertRaisesRegex(ValueError, "does not cover"):
            frames(capture(), 42, 1000, 8000, 1000)

    def test_gpu_active_requires_complete_dominant_chain_coverage(self):
        def with_gpu(incomplete):
            rows = list(csv.reader(io.StringIO(capture())))
            rows[0].append("msGPUActive")
            for row in rows[1:]:
                row.append("NA" if row[0] != "42" or (incomplete and row[2] == "1200") else "24")
            out = io.StringIO()
            csv.writer(out).writerows(rows)
            return frames(out.getvalue(), 42, 1000, 4000, 1000)

        self.assertEqual(with_gpu(False)["gpu_active_p95_ms"], 24)
        self.assertEqual(with_gpu(False)["gpu_active_coverage"], 1)
        self.assertEqual(with_gpu(True)["gpu_active_coverage"], 29 / 30)
        self.assertIsNone(with_gpu(True)["gpu_active_p95_ms"])
        self.assertIsNone(frames(capture(), 42, 1000, 4000, 1000)["gpu_active_p95_ms"])

    def test_energy_is_clipped_and_never_extrapolates(self):
        samples = [sample(stamp) for stamp in (0, 2000, 4000)]
        result = telemetry(samples, 1000, 3500, 1000, 25)
        self.assertEqual(result["gpu_board_energy_j"], 300)
        self.assertEqual(result["gpu_j_per_rendered_frame"], 12)
        self.assertEqual(result["process_cpu_logical_cores"], 2)
        self.assertEqual(result["sampled_peak_working_set_bytes"], 3000)
        self.assertIsNone(result["gpu_average_fan_pct"])
        self.assertIsNone(telemetry(samples[:2], 1000, 3500, 1000, 25)["gpu_board_energy_j"])

    def test_pairing_reports_failed_arms_without_including_them_in_deltas(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "series.json").write_text(json.dumps({"pairs": 2, "measure_seconds": 3}))
            for pair in (1, 2):
                for arm in ("baseline", "experimental"):
                    path = root / f"{pair:02d}-{arm}"
                    path.mkdir()
                    run = {"pair": pair, "arm": arm, "pid": 42, "start_qpc": 1000, "end_qpc": 4000,
                           "qpc_frequency": 1000, "presentmon": {"exit_code": 0},
                           "app": {"exit_code": -1, "forced_stop": True}, "app_exited_before_cleanup": False}
                    (path / "run.json").write_text(json.dumps(run))
                    (path / "telemetry.json").write_text(json.dumps([sample(i) for i in range(0, 5000, 1000)]))
                    (path / "presentmon.csv").write_text(capture())
                    log = "input script: played on pad slot 0"
                    if (pair, arm) == (2, "experimental"):
                        log += "\nDXGI_ERROR_DEVICE_REMOVED"
                    (path / "larp.stdout.log").write_text(log)
            report = compare(root)
            self.assertEqual(report["status"], "failed")
            self.assertEqual(report["complete_pairs"], 1)
            self.assertEqual(report["metrics"]["rendered_fps"]["paired_delta_median"], 0)
            output = root / "comparison.md"
            write_markdown(output, report)
            self.assertIn("Pair 2 experimental **failed**", output.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
