# Alder Lake and Ampere implementation progress

This campaign starts at `72223b97cd8409decd1bdbc7e58e03d846a22d3e` on
`optimization/alder-lake-ampere`. The target is a native Windows x64
i9-12900KF and RTX 3090 Ti with 64 GB DDR5. The frame budget is 33.333 ms.
The prior manifest correction, worker controls and A/B harness remain in use.

## Implemented changes

Seven correctness fixes, four work-reduction changes and one portable-test
change. Eleven focused tests were added and one infinite-wait test was
updated. The changes introduce no configuration keys.

| Type and commit | Root cause, implementation and test |
| --- | --- |
| Correctness `e71027af0b3e6c013038f8630a85552c0fb3fce7` | `crates/larp-gpu/src/pipeline/make.rs`, `run_with_frame_budget`. A stale recording thread could reset a newer frame's wait budget. An explicit empty state and monotonic frame check keep reservations in the current frame. The regression interleaves old and new reservations under one outstanding wait. Upstream issue [#4270](https://github.com/larpcity/larp/issues/4270) and open overlapping [PR #4283](https://github.com/larpcity/larp/pull/4283). |
| Correctness `8b5da534c57af96f4e3dc792da58fa10c539cd0f` | `pipeline/make.rs`, `register_worker`, `WorkerRegistration::drop`, and `boost_maker`. Retired compiler workers retained duplicated thread handles. The worker now owns a registration which clears and closes its published handle under the lock already used by priority borrowers. The Windows test checks retirement clears the published slot. |
| Work reduction `31041ded366bb1c1213e3158c8887e91d41005bc` | `crates/larp-core/src/worker_cpu.rs`, `Selection::update` and `Policy::select`, with callers in `pipeline/make.rs` and `crates/larp-hle/src/modules/dstorage.rs`. Workers used to reapply an identical CPU selection every job. A successful transition is remembered per worker. Pipeline changes still share the boost lock, and failures leave the last successful state recorded for retry. The portable test checks repeated, failed and successful transitions. This optimization follows the existing opt-in role policies. |
| Correctness `3124a5216b9595bba2449e9acc396d69c138eb86` | `crates/larp-hle/src/modules/waits.rs`, `wait_with_spin` and `remaining_wait_ms`. The opt-in poll loop restarted the full finite timeout. The final host wait now receives the monotonic remaining duration rounded up to milliseconds. The new duration test checks rounding and exhaustion. The infinite-wait test still checks forwarding of the original infinite timeout. Windows dispatch and timer granularity can still extend actual wall time. See `docs/faq.md` and `docs/environment-variables.md`. |
| Work reduction `8ded9351fcdbaa20722ba0ecad34ca71c062508d` | `crates/larp-gpu/src/host.rs`, `relay_worker` and `landable`. The relay used to allocate a fence vector for the entire pending line under its mutex. It now scans the same fence snapshot directly and stops at the first unsatisfied dependency. The test checks ordered landing across two queues and stops before dependent writes or signals. It changes no submission, barrier, fence or copyback ordering. |
| Correctness `d83fde1c7c7f09d4597ad1774a358668d25f3e02` | `host.rs`, `landable` and `relay_worker`. D3D12's removed-device sentinel could be compared as if it were the largest successful completion. The relay now rejects the sentinel before draining its line and uses the existing failure path after unlocking. The test covers removal reported by either queue. The existing subsequent device check remains useful for other removal paths. |
| Work reduction `2c597821af3334bafc737b9616868641a8a972ae` | `crates/larp-pipeline/src/cache.rs` and `crates/larp-gpu/src/shader_cache.rs`, `Cache::get_or_convert_parts` and `cached`. A shader cache hit previously allocated and copied the full key input. Hashing the slices incrementally preserves the exact key byte stream. Only a miss that wins conversion concatenates slices for the converter. A portable test proves equivalent keys, output and one conversion across segmentations. PSO adapter, driver and PIX scoping are unaffected. |
| Correctness `251ad6cda0c2005c10ac4ac1040ced031d91b097` | `host.rs`, `wait_gpu_event`, synchronous submissions and card/long waits. Some paths treated every non-timeout Win32 status as a signal, including failed waits. GPU work is now processed as complete only on a successful event signal. Unrecoverable wait failure follows the existing GPU diagnostic failure path. The test distinguishes successful, timed-out, failed and abandoned statuses. |
| Correctness `d565f9e02a6331dedbc6e3f42d2a4c1256a011ff` | `crates/larp-gpu/src/cardmem.rs`, `look_locked`, `may_place` and `reserve_placement`. Concurrent admissions could both see the same budget remainder or race its reset. Sampling and admission now use the same lock, preserving the existing four-fifths shadow policy. Bounds checks avoid overflowing the comparison. The test covers oversubscription, exact fit and a maximal request. The sampled budget still approximates WDDM usage, and a failed subsequent allocation can consume an allowance until the next sample. |
| Test portability `32e4fe22a30d674abb9e260066d49f11f94ea71f` | `crates/larp-shader/src/emit/validator.rs`, `Validator::load`. Portable tests linked Windows DLL APIs even when they could run without the Windows SDK validator. Non-Windows loading now returns an unavailable error. The Windows load path remains in use on Windows. The portable shader suite links and runs. |
| Work reduction `e9a238ad2ad4f71c38c78d6578d41dbabada5396` | `crates/larp-shader/src/emit/bitcode/opt.rs`, `Module::merge`. The pass allocated a second body vector for each block. Stable in-place filtering reuses the buffer and preserves the visit order and every existing keep/remove decision. A test checks retained allocation and store order. Before/after synthetic bitcode and DXIL digests matched. No architecture-specific code generation was added. |
| Correctness `940a3f64280cd59505792bd2f27f292335d8ca89` | `crates/larp-hle/src/modules/audio.rs`, `submit` and `notify_completion`. ACP completion checked one byte, then wrote four bytes after releasing the heap lock. It now verifies alignment and the full range while holding the allocation lock through the volatile store. A portable audio test covers unaligned, partial, valid and freed ranges. The wider APU host/title shared-memory lifetime model remains separate work. |

## Upstream and boundaries of this pass

Upstream `larpcity/larp` main was `26f9a8e` when checked. The grouped
issue and PR backlogs were consulted. [PR #3530](https://github.com/larpcity/larp/pull/3530)
overlaps the manifest exclusion already on this branch. [PR #4355](https://github.com/larpcity/larp/pull/4355)
addresses publication durability and empty entries, while the cache change
here preserves keying and removes hit-time work. No upstream patch was imported.

- [#3285](https://github.com/larpcity/larp/issues/3285) and
  [#3977](https://github.com/larpcity/larp/issues/3977) still need paired
  ETW traces, including GPU idle gaps, process commit and driver-cache I/O.
  Nothing here establishes a cause for the performance regression or for
  driver DXCache paging.
- [#3876](https://github.com/larpcity/larp/issues/3876) needs the failing
  allocation call and unwind/exception context. The WDDM admission fix
  reduces a verified accounting race and does not resolve that report.
- [PR #4391](https://github.com/larpcity/larp/pull/4391) needs mapped
  write, PCIe traffic and residency measurements on the target before
  adopting write-back upload placement. No upload policy changed.
- Queue batching, a shared adaptive CPU budget, Ampere-specific shader
  lowering and a new pacing authority remain deferred. Proof is needed
  for queue dependency semantics and lease lifetimes, or measurements
  showing worker contention and shader hotspots. Existing wave behavior,
  barriers, swap-chain timing, game-clock settings and simulation rate
  are unchanged. Visual and audio defect reports without a tested root
  cause still need a native capture or deterministic reproduction.

## Validation

- Portable workspace subset: 159 passed, 6 ignored. Shader tests with
  diagnostics: 102 passed, 4 ignored. Standalone audio suite: 25 passed.
- Five extracted pure regression cases passed for the pipeline budget,
  relay prefix/removal, WDDM arithmetic and wait deadline. These runs
  exercise the source logic without executing the Windows APIs.
- The release synthetic shader test matched both output fingerprints
  before and after instruction-buffer compaction. These are sample
  equivalence checks, not a general proof for all shaders.
  - 50-module digest: `13f1e2ee9036e4484437326c0a5560332891351293c6f2ebabe3f9e9e7d2a436`
  - Large-shader digest: `1ce2a334675d1ef9b666945ef890f3a88bfbe0c1d87eb691f50f2256fcf0a02d`
- The local Python suites cover 87 tests. Node guardrails cover 11.
  The CI source scan, locale JSON checks and diff whitespace check passed.
- Portable Clippy completed with warnings. Repository-wide rustfmt
  check reported existing formatting drift, including in the baseline's
  application build script. The campaign avoids unrelated reformatting.
- Windows x64 Rust checks for GPU and HLE, including test code, use a
  scratch copy with native allocator compilation bypassed and BLAKE3's
  portable feature. The native Windows build, Windows tests, actual DXIL
  validation on Windows and gameplay cannot be claimed from this check.

## Local activation and A/B order

Start with Series X, a fixed output and upscaler, native 30 FPS via
`LARP_FRAME_RATE=30`, frame generation off, stock driver settings and
default workers. Leave polling off. Verify the title cap and actual
display cadence before applying worker changes. The fixes and portable
work-reduction changes require no activation flag.

1. Compare `72223b9` against this branch with default workers, the same
   warm snapshot and a fixed input script. Run a short capture to check
   the swap chain and telemetry before longer paired runs.
2. Test `LARP_PIPELINE_BACKGROUND_CPU=efficient` alone. Trace CPU sets,
   urgent priority promotion and pipeline wait tails. Add independent
   startup and steady caps only in separate runs. Use `8` as a first
   exploratory count, with the detected default as control.
3. Test `LARP_DSTORAGE_BACKGROUND_CPU=efficient` alone on a dense
   streaming route. Verify high-priority and mip work use default CPU
   sets, and check I/O tails, pop-in and audio. Restore any variable by
   unsetting it and restarting the title.
4. Run long warm and cold soaks with budget/commit telemetry and debug
   diagnostics in separate runs. Verify device loss and event-error
   diagnostics where safely reproducible. Compare rendered and displayed
   percentiles, energy per rendered frame, thermals and fan speed.
   See `tools/measure/ANALYZE.md` for the capture procedure.

No target hardware, native Windows game run or measured FPS, energy,
temperature, noise or VRAM improvement was available for this campaign.
