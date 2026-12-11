# analyze.py: a redacted report of one measurement run

`analyze.py` reads the files one `tools/measure/Measure-Scene.ps1` run writes (`<tag>.summary.json`,
`<tag>.presentmon.csv`, `<tag>.log`; the scripts are in #664) and needs nothing else: Python 3.10+, standard
library only, no title, GPU or PresentMon.

`analyze.py` (optional, Python 3.10+, standard library only) checks one run's evidence and writes a redacted
`<tag>.report.json` (schema `larp-measure-report@1`, see `report.schema.json`) plus a short `<tag>.summary.md`
that is safe to review before attaching. It never starts the title and never parses or runs a game file. The
identity hashes (`--game`, `--save`, ...) read the whole files you name, locally; only their SHA-256 digests go into
the report.

If you plan to share a Windows capture, run `analyze.py` on the PC that recorded it.
`host.cpu` and `host.ram_bytes` describe the PC running the analyzer. Copying the same
three input files to another PC can therefore change those fields while the captured frame
times stay the same. For a log you received from someone else, its startup `cpu` line
names the original processor. The first number on its `memory` line gives physical RAM
in whole MiB. The later commit-limit number includes the page file.

```powershell
python tools\measure\analyze.py --summary measure-out\main-1.summary.json `
  --scene-id town --measure-sec 300 --presentmon-exit 0 `
  --game D:\game\<title>.exe --save D:\larp-measure\data\<title id>\saves\<save> `
  --presentmon C:\tools\PresentMon.exe
```

The CSV and log are inferred beside the summary (`--csv` / `--log` override). PresentMon v2 (`TimeInMs` /
`CPUStartTimeInMs` / `CPUStartTime`), v1 (`TimeInSeconds`) and older CSVs are all read; without a usable time
column the duration is the sum of the frame gaps. When both the summary and the CSV give a duration,
the report uses the shorter one to check how much of the requested window was captured. Exit code and `status`:

- **pass (0)** — summary `valid`, usable PresentMon capture, recognized log, no crash or device removal,
  log not stale, full timing versus `--measure-sec`.
- **fail (1)** — a confirmed crash or GPU device removal in the log or exit code.
- **inconclusive (2)** — the evidence does not support a verdict: unreadable/invalid summary, black/menu
  run, missing or unusable CSV/log, unknown or stale log, incomplete timing, non-zero PresentMon exit.

Usernames, absolute paths, hostnames, e-mails and IPs are stripped from the report; version fields and
hashes are kept. Metrics are observations, not gates. Tests: `python -m unittest discover -s tools/measure/tests -v`.

## Paired A/B capture on Windows

Use PowerShell 7.2+, Python 3.10+, and PresentMon 2.x CLI with
`--v1_metrics`, `--qpc_time` and display tracking. Confirm ETW capture
permissions with a short local run. NVIDIA telemetry is optional and uses
`nvidia-smi.exe` on PATH. Select the adapter running Larp with `-GpuIndex`
when there are multiple NVIDIA GPUs.

Prepare two runnable Larp packages with identical runtime DLLs and assets,
a steady-world save/settings snapshot, a warm Larp cache snapshot with a
`pipelines` subdirectory, and a timed gamepad input script. Use immutable
snapshots outside the output directory. Set `WarmupSeconds` so both arms
are interactive in the same scene before scoring begins. Script timing
is relative to process start. Run one short pair first and confirm the
route and actual environment in the logs.

For an initial 30 FPS experiment, create `common.json` containing
`{"LARP_FRAME_RATE":"30"}`. As an example, an `experiment.json` containing
`{"LARP_PIPELINE_BACKGROUND_CPU":"efficient"}` changes the pipeline worker
placement for the experimental arm. Omit the experiment file to compare
only the builds. JSON values are strings or null. A null removes the
common value in that arm. Windows paths may use PowerShell single quotes.

```powershell
pwsh -NoProfile -File tools/measure/Measure-AB.ps1 `
  -Baseline 'D:\baseline\bin\larp.exe' -Experimental 'D:\experiment\bin\larp.exe' `
  -GameExe 'D:\game\game_scarlett_master.exe' -PresentMon 'D:\tools\PresentMon.exe' `
  -CacheSnapshot 'D:\benchmark\warm-cache' -DataSnapshot 'D:\benchmark\save' `
  -InputScript 'D:\benchmark\route.txt' -OutputDirectory 'D:\benchmark\capture-01' `
  -CommonEnvironment common.json -ExperimentalEnvironment experiment.json `
  -Pairs 5 -WarmupSeconds 120 -MeasureSeconds 180 -CooldownSeconds 30
```

The harness alternates baseline-first and experimental-first pairs. It
restores the same cache and data snapshots to the same scratch paths before
each arm and reads one copied script. Snapshot sources are untouched. It
strips inherited `LARP_*` switches, turns off frame generation, mods and
`LARP_GPU_TIMING`, and filters PresentMon by PID. The configured capture uses
a fixed QPC window after launch. A single dominant swap chain is required.
The harness keeps the CSV, process logs, fresh crash logs, timestamps and
telemetry per arm. It tries a normal window close and records any forced
cleanup. The last run's scratch cache and data remain inside the output
directory.

Identical seed bytes do not guarantee identical cache hits. A warm
manifest also keys on the executable and cache location, so check both
arms' cache logs. The harness does not restore NVIDIA's driver cache or
the OS file cache. Keep driver, display mode, resolution, upscaler,
power policy and recording load fixed. If the driver or another process
adds generated frames, disable that feature before using rendered
FPS as the application-present rate. Keep run settings and raw logs
private where they contain local paths or other sensitive data.

Use `comparison.md` and `comparison.json` for per-arm capture status,
rendered/displayed rates and frame-time tails, and medians of within-pair
deltas. Rendered FPS counts application presents with frame generation off.
Displayed FPS counts display events attributed to that swap chain; it
does not count monitor refreshes of an unchanged frame. CPU measures
process CPU time, and memory is sampled process working set and private
bytes. GPU metrics describe the whole selected board. Fan speed is the
percentage reported by the driver. Energy per rendered frame integrates
board power over the same QPC window as frame counts and is unavailable if
samples do not cover the whole window. No process or wall-power estimate
is inferred. Latency and thermals can change if capture or sampling
overhead is material, so leave all instrumentation settings identical.

Report statuses describe evidence, not a recommendation to ship.
Limit paired deltas to valid pairs, review dropped presents and compare
image quality separately. Exit codes: 0 complete pairs, 1 observed crash
or unexpected nonzero app exit, 2 incomplete evidence. Re-run the portable
comparison with `python tools/measure/compare_ab.py <output-directory>`.


### GPU active time

When PresentMon supplies the v1 msGPUActive field, the A/B comparison reports coverage and GPU-active P50/P95/P99 for the dominant swap chain in the shared QPC window. A missing or invalid sample suppresses those percentiles for that arm. GPU active time is an ETW attribution estimate, separate from summed card-zone timings and board power. NVIDIA-SMI core temperature is not hotspot telemetry. Keep a separate timestamped hotspot log from a verified sensor source when thermals are part of the comparison.
