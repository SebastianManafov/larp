#!/usr/bin/env python3
"""Compare paired Measure-AB captures using their shared QPC timebase."""

import argparse
import csv
import io
import json
import statistics
from collections import Counter
from pathlib import Path

from analyze import (
    CRASH_EXIT_CODES,
    DEVICE_REMOVED_EXIT_CODES,
    _finite_float,
    _percentile,
    parse_log_text,
    read_text,
)

ARMS = ("baseline", "experimental")
GPU_FIELDS = ("power_w", "temperature_c", "utilization_pct", "fan_pct")


def read_json(path):
    return json.loads(read_text(path))


def frame_times(stamps, frequency):
    intervals = [(b - a) * 1000 / frequency for a, b in zip(stamps, stamps[1:]) if b > a]
    ordered = sorted(intervals)
    return {
        label: _percentile(ordered, percentile) if ordered else None
        for label, percentile in (("p50", 50), ("p95", 95), ("p99", 99), ("p99_9", 99.9))
    }


def frames(text, pid, start, end, frequency):
    reader = csv.DictReader(io.StringIO(text))
    required = {"ProcessID", "SwapChainAddress", "QPCTime", "Dropped", "msUntilDisplayed"}
    if not required.issubset(reader.fieldnames or ()):
        raise ValueError("PresentMon v1 CSV is missing PID, swap chain, QPC or display columns")
    rows = []
    for row in reader:
        if row["ProcessID"] != str(pid):
            continue
        stamp = int(row["QPCTime"])
        if start - frequency <= stamp <= end + frequency:
            rows.append((stamp, row))
    counts = Counter(row["SwapChainAddress"] for stamp, row in rows if start <= stamp < end)
    candidates = counts.most_common(2)
    if not candidates or not candidates[0][0]:
        raise ValueError("no swap chain presented in the measurement window")
    if len(candidates) == 2 and candidates[1][1] * 4 >= candidates[0][1]:
        raise ValueError("multiple active swap chains with no clear dominant chain")
    chain = candidates[0][0]
    rendered = []
    gpu_active = {}
    displayed = []
    display_status_unknown = False
    for stamp, row in rows:
        if row["SwapChainAddress"] != chain:
            continue
        in_window = start <= stamp < end
        if in_window:
            rendered.append(stamp)
            busy = _finite_float(row.get("msGPUActive"))
            if busy is not None and busy >= 0:
                gpu_active[stamp] = busy
            else:
                gpu_active.setdefault(stamp, None)
        if row["Dropped"] not in ("0", "1") and in_window:
            display_status_unknown = True
        if row["Dropped"] == "0":
            latency = _finite_float(row["msUntilDisplayed"])
            if latency is None or latency < 0:
                display_status_unknown |= in_window
                continue
            shown = stamp + round(latency * frequency / 1000)
            if start <= shown < end:
                displayed.append(shown)
    rendered = sorted(set(rendered))
    displayed = sorted(set(displayed))
    if len(rendered) < 2 or rendered[0] - start > frequency or end - rendered[-1] > frequency:
        raise ValueError("PresentMon does not cover the measurement window")
    seconds = (end - start) / frequency
    busy = sorted(value for value in gpu_active.values() if value is not None)
    # A partial series can hide expensive frames. Report coverage, but
    # compare percentiles only when every rendered present has a sample.
    complete_busy = busy if len(busy) == len(rendered) else None
    return {
        "gpu_active_coverage": len(busy) / len(rendered),
        "gpu_active_p50_ms": _percentile(complete_busy, 50) if complete_busy else None,
        "gpu_active_p95_ms": _percentile(complete_busy, 95) if complete_busy else None,
        "gpu_active_p99_ms": _percentile(complete_busy, 99) if complete_busy else None,
        "rendered_frames": len(rendered),
        "displayed_frames": None if display_status_unknown else len(displayed),
        "rendered_fps": len(rendered) / seconds,
        "displayed_fps": None if display_status_unknown else len(displayed) / seconds,
        **{f"rendered_{k}_ms": value for k, value in frame_times(rendered, frequency).items()},
        **{f"displayed_{k}_ms": None if display_status_unknown else value
           for k, value in frame_times(displayed, frequency).items()},
    }


def clipped_segments(samples, clock, field, start, end, frequency):
    points = {}
    for sample in samples:
        stamp, value = sample.get(clock), _finite_float(sample.get(field))
        if isinstance(stamp, int) and value is not None and value >= 0:
            points[stamp] = value
    ordered = sorted(points.items())
    for (a, va), (b, vb) in zip(ordered, ordered[1:]):
        if b - a > 3 * frequency:
            continue
        left, right = max(a, start), min(b, end)
        if left < right:
            yield (
                right - left,
                va + (vb - va) * (left - a) / (b - a),
                va + (vb - va) * (right - a) / (b - a),
            )


def telemetry(samples, start, end, frequency, frame_count):
    metrics = {}
    span = end - start
    for field in GPU_FIELDS:
        segments = list(clipped_segments(samples, "gpu_qpc", field, start, end, frequency))
        covered = sum(dt for dt, _, _ in segments)
        area = sum(dt * (a + b) / 2 for dt, a, b in segments)
        metrics[f"gpu_{field}_coverage"] = covered / span
        metrics[f"gpu_average_{field}"] = area / covered if covered else None
        if field == "power_w":
            # Never extrapolate missing or poorly spaced power data.
            joules = area / frequency if covered == span else None
            metrics["gpu_board_energy_j"] = joules
            metrics["gpu_j_per_rendered_frame"] = joules / frame_count if joules is not None and frame_count else None
    cpu = list(clipped_segments(samples, "cpu_qpc", "cpu_seconds", start, end, frequency))
    if sum(dt for dt, _, _ in cpu) == span and all(b >= a for _, a, b in cpu):
        metrics["process_cpu_seconds"] = sum(b - a for _, a, b in cpu)
        metrics["process_cpu_logical_cores"] = metrics["process_cpu_seconds"] * frequency / span
    else:
        metrics["process_cpu_seconds"] = metrics["process_cpu_logical_cores"] = None
    for field in ("working_set_bytes", "private_bytes"):
        values = [_finite_float(sample.get(field)) for sample in samples
                  if start <= sample.get("cpu_qpc", -1) < end]
        metrics[f"sampled_peak_{field}"] = max((value for value in values if value is not None), default=None)
    return metrics


def run_result(path, pair, arm, measure_seconds):
    result = {"pair": pair, "arm": arm, "status": "inconclusive", "reason": None, "metrics": {}}
    try:
        run = read_json(path / "run.json")
        if (run["pair"], run["arm"]) != (pair, arm):
            raise ValueError("run identity does not match its directory")
        log_paths = sorted(path.glob("larp.*.log")) + sorted(path.glob("crashes-*.log"))
        log = "\n".join(read_text(log_path) for log_path in log_paths)
        status = parse_log_text(log)
        app = run.get("app") or {}
        exit_code = app.get("exit_code")
        result["app_exit_code"] = exit_code
        result["app_forced_stop"] = app.get("forced_stop")
        early_exit = run.get("app_exited_before_cleanup")
        crash = (
            status["crash"] or status["device_removed"] or
            (not app.get("forced_stop") and exit_code in CRASH_EXIT_CODES | DEVICE_REMOVED_EXIT_CODES) or
            (early_exit and exit_code not in (0, None))
        )
        if crash:
            result.update(status="failed", reason="crash, device removal or unexpected nonzero exit")
            return result
        if run.get("error") or early_exit:
            raise ValueError("capture failed or Larp exited before cleanup; see run.json")
        if (run.get("presentmon") or {}).get("exit_code") != 0:
            raise ValueError("PresentMon did not exit successfully")
        if "input script: played on pad slot 0" not in log:
            raise ValueError("Larp did not confirm the input script")
        start, end, frequency = (run[key] for key in ("start_qpc", "end_qpc", "qpc_frequency"))
        if frequency <= 0 or end - start != measure_seconds * frequency:
            raise ValueError("invalid QPC window")
        metrics = frames(read_text(path / "presentmon.csv"), run["pid"], start, end, frequency)
        metrics.update(telemetry(read_json(path / "telemetry.json"), start, end, frequency, metrics["rendered_frames"]))
        result.update(status="pass", metrics=metrics)
    except (OSError, ValueError, KeyError) as error:
        # Keep machine-local path details in the raw run files.
        result["reason"] = "missing capture artifact" if isinstance(error, OSError) else str(error)
    return result


def compare(root):
    series = read_json(root / "series.json")
    pairs = [
        [run_result(root / f"{index:02d}-{arm}", index, arm, series["measure_seconds"]) for arm in ARMS]
        for index in range(1, series["pairs"] + 1)
    ]
    completed = [(a["metrics"], b["metrics"]) for a, b in pairs if a["status"] == b["status"] == "pass"]
    metrics = {}
    if completed:
        for key in completed[0][0]:
            values = [(a[key], b[key]) for a, b in completed if a[key] is not None and b[key] is not None]
            metrics[key] = {
                "pairs": len(values),
                "baseline_median": statistics.median(a for a, _ in values) if values else None,
                "experimental_median": statistics.median(b for _, b in values) if values else None,
                "paired_delta_median": statistics.median(b - a for a, b in values) if values else None,
            }
    records = [run for pair in pairs for run in pair]
    failed = sum(run["status"] == "failed" for run in records)
    status = "failed" if failed else "pass" if len(completed) == series["pairs"] else "inconclusive"
    return {
        "schema": "larp-ab-report@1", "status": status, "complete_pairs": len(completed),
        "expected_pairs": series["pairs"], "runs": records, "metrics": metrics,
    }


def write_markdown(path, report):
    def number(value):
        return "—" if value is None else f"{value:.4g}"

    lines = [
        "# LarpCity A/B benchmark", "",
        f"Status **{report['status']}**. Complete pairs {report['complete_pairs']}/{report['expected_pairs']}.", "",
        "| Metric | Paired samples | Baseline median | Experimental median | Median paired delta |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for key, stats in report["metrics"].items():
        cells = [number(stats[k]) for k in ("baseline_median", "experimental_median", "paired_delta_median")]
        lines.append(f"| {key} | {stats['pairs']} | {' | '.join(cells)} |")
    lines += ["", "## Runs", ""]
    for run in report["runs"]:
        lines.append(f"- Pair {run['pair']} {run['arm']} **{run['status']}**"
                     + (f" — {run['reason']}" if run["reason"] else ""))
    lines += ["", "Pass means capture completed. Review the route and image quality independently.", ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    root = parser.parse_args().directory
    report = compare(root)
    (root / "comparison.json").write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    write_markdown(root / "comparison.md", report)
    return {"pass": 0, "failed": 1, "inconclusive": 2}[report["status"]]


if __name__ == "__main__":
    raise SystemExit(main())
