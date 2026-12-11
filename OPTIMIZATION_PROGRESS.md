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

## Campaign II — GPU completion, allocation accounting, and work reduction

Baseline `d03df019d359d0b512ecd51ccb58c6f4ce7aaf3b`. This pass adds three
correctness groups, four CPU work-reduction groups, and ten focused regression
tests plus a release microbenchmark. No new runtime settings are required.

| Change | Root cause, implementation and validation |
| --- | --- |
| `1dcd65f` GPU completion | `crates/larp-gpu/src/host.rs` adds `completed_fence` and `confirm_fence` for scheduling comparisons and verification after event waits. A removed-device sentinel is refused before a fence value can permit reuse. `Host::read_now` and `Host::run_own` distinguish pre-submit errors from signal or event-registration failures after a list was handed to the driver. `dlssfg.rs` applies checked completion before allocator reuse and fails through the existing diagnostic path if resize or teardown runs out of time while work remains live. The value-domain test includes the sentinel and its nearest valid predecessor. These changes extend Campaign I's relay and event-status coverage. |
| `5ddf2c3` shadow VRAM reservation | `crates/larp-gpu/src/cardmem.rs` grants an owned provisional charge through `reserve_shadow`. Both placements in `shadow.rs` commit only after successful creation, and early returns roll back via Drop. Pending charges survive new WDDM samples. An allocation already visible to WDDM can be conservatively counted twice until resampling. The regression exercises exact fit, oversubscription, cancellation across resampling and unavailable figures. |
| `c1791e2`, `31c58f4`, `78b56d9`, `8ffe265` cache recovery | `crates/larp-pipeline/src/cache.rs` validates under the existing per-key lock on misses, rejects empty outputs, and accepts a concurrent publisher after a failed rename only when its output validates. A typed lookup returns the very value it decoded and atomically replaces invalid entries. `crates/larp-gpu/src/shader_cache.rs` no longer unlinks a path outside the cache lock or repeatedly retries corrupt entries. It checks DXBC/DXIL sizes and part bounds during its existing decode, without rehashing the payload. Tests cover empty output, concurrent repair, failed publication cleanup and retry, and malformed container framing. [Upstream PR #4355](https://github.com/larpcity/larp/pull/4355) was open and unmerged. Segmented keys and PSO identity remain compatible. The existing PSO blob reader already verifies its envelope and checksum. This pass does not add forced disk synchronization or guarantee payload integrity against arbitrary bit changes. |
| `fe912e1` relay buffers | `host.rs` keeps the ready-item and in-hand write buffers across ordinary landings, with a 64 KiB retained-capacity limit per scratch vector. The test verifies reusable backing storage and releases an oversized allocation. Drain boundaries and title-visible publication order are unchanged. |
| `58eb5fd`, `af2bf12`, `b3eb8e4` copy ranges | `shadow.rs::join_in_place` and `host.rs::join_ranges` compact sorted overlapping and adjacent intervals in the original allocation. This also covers buffer readback range joining in `copyback/readbacks.rs`. The test verifies output ranges and allocation identity. The release benchmark compares the former output-vector implementation and checks identical ranges. |
| `7a5f145` readback declarations | `HostList::visit_readback_writes` and `copyback/readbacks.rs::copies` remove a cloned vector of declarations and per-declaration range clones. The visitor holds only the list's existing deferred lock while reading immutable shadow metadata and accumulating ranges. Liveness checks, GPU buffer creation and COM work remain outside that lock. A test checks clipped partial writes and ranges wholly outside the target. |
| `c47943e` compiler scratch | `crates/larp-shader/src/emit/bitcode/opt.rs::Module::merge` reuses a temporary phi key after duplicate lookups. Unique keys still move into the table. The new test verifies that reversed incoming order deduplicates a phi while different predecessor/value assignments stay distinct. |
| `89d8b5a` Windows Actions | `.github/workflows/ci.yml` includes the experimental branch in the native Windows build and test matrix, locks dependency resolution, and stages `larp.exe` and the generated replacement shaders for a seven-day artifact. No SDK, allocator, or proprietary binary was added to the repository. |

### Audit boundaries and outstanding checks

- The D3D12MA texture path takes the growth decision before entering the internal allocator. Concurrent calls can use the same headroom estimate, but the decision is advisory. The shim deliberately permits growth after an existing-pool miss and gives oversized textures their own allocation. This is separate from shadow reservation admission. A stricter policy needs an explicit title-visible fallback for required textures and native workload measurements.
- The remaining host-clock event waits and completion queries account for telemetry. They do not authorize retirement. Native testing should exercise fence loss, window resize, readback, and teardown. Persistent failure to register the relay wait still follows its prior retry behavior without landing incomplete work.
- The descriptor lookup cache holds identities from an append-only backing table. Safe eviction would require a lifetime model for existing raw pointers and cached identities. No eviction or additional descriptor cache was introduced. DirectStorage queue selection, fairness, and mip-visibility ordering need scheduler traces before an algorithm change. This pass adds no SIMD or Ampere-specific lowering without evidence that it improves the target workload.
- The final cache framing check is structural. It does not replace DXIL validation or the driver's checks. Existing descriptor, input, and title asset behavior was preserved. The broader retained-resource and hardware-only visual issues remain in the earlier notes.

### Validation and local sequence

- 265 portable workspace tests passed with 10 ignored, combining the last portable run with the final shader-only rerun. The standalone audio suite passed 25. Seven extracted GPU/accounting/cache helper tests passed, including the native fence sentinel domain test compiled as pure logic. The Python and Node suites passed 87 and 11. Cache Clippy and the whitespace check passed.
- A release-mode extracted range benchmark used seven alternating trials with 400 joins of 4,096 ranges per trial. Median elapsed time was **24.808 ms previous, 23.976 ms in place**. The previous implementation creates one output allocation of 65,536 bytes per nonempty join on this 64-bit host. The new path keeps the input allocation. The benchmark includes input cloning and sorting, and describes synthetic CPU work only.
- Both release synthetic shader output digests match Campaign I after phi-key reuse, including the 50 seeded modules and the large-shader sample.
- An actual Windows-target build attempt stopped at the missing MSVC assembler `ml64.exe`. No native allocator bypass was used. GitHub accepted the branch and workflow pushes. The Actions API showed no branch runs and denied access to repository Actions permissions with HTTP 403. No native CI result or downloadable artifact is available.
- On the target, first build and run the Windows tests, including the existing PSO scope test. Compare the default native 30 FPS configuration against `d03df01`, then test cold/warm shader cache recovery, resizing and mip readbacks, and finally dense streaming and a long soak. Keep Series X, a fixed output mode, frame generation off and stock driver settings for the primary A/B. Apply only one existing Alder Lake scheduling variable at a time after the default run. No gameplay FPS, power or visual-quality change has been measured.

## Performance-Only Campaign

The comparison baseline is `c7ceb046bd62b7acd0897060952b17e6ef1253f9`. The target remains native Windows x64, Core i9-12900KF and RTX 3090 Ti. The portable and compiled-shader measurements below were collected without the title or target PC.

| Commit | File and entry point | Verified work removed and invariants |
| --- | --- | --- |
| `8e6f610` | `crates/larp-shader/src/emit/bitcode/opt.rs`, `Module::simplify` | Lowers unsigned division and remainder by an exact power of two greater than one to logical shift and AND. Fuses chained constant OR or XOR masks. The regression fixture checks high-bit masks, a shift of 31, dead inner-mask elimination, and that division by three stays a division. The rules operate on integer bit patterns and leave signed and floating-point operations alone. |
| `ab0ba90` | `crates/larp-gpu/src/shadow.rs`, `changed_runs_avx2` | Skips uniform 128-byte spans and identifies dirty-run boundaries from transitions in comparison masks. Keeps the existing output allocation and scalar dispatch fallback. The emitted ranges, offsets, ordering, and resulting copy plan are unchanged. Existing fuzz coverage and the new vector-group/unaligned-tail test passed. |
| `bbcd321` | `crates/larp-gpu/src/list.rs`, `host_lists_of`, `host_parts`, `detach` | Removes an intermediate vector per nonempty title list in synchronous enumeration, diagnostic enumeration, and detachable index bookkeeping. Detached parts append contiguously, so repeated submissions can expand the same range of indices. Earlier parts stay ahead of the current part, and the final part still owns uploads and state. Native submit/replay coverage remains pending. |
| `1a802f8` | `shaders/replace/b96880482a17f632.compute.hlsl`, `triangle_indices` | The opt-in variant reuses the first word of the existing packed-header `Load2` for the index-table offset. It requires the same stable packed geometry for the invocation. Both DXC builds reduce static raw-buffer loads from 56 to 55. Runtime memory transactions, visual equivalence and GPU time require native validation. |
| `f8b59e0` | `crates/larp-hle/src/modules/dstorage.rs`, `Lanes::start` | For a fitting leader among N nonempty lanes, computes one staging charge instead of N+1, counting the previous repeated post-pop calculation. On budget bypass, carries the selected charge out of the scan. The ordering key, bypass limit, admission predicate and staging lifetime stay the same. Native scheduler tests remain pending. |
| `360b0a5`, `5c9fd9d` | `tools/build/Build-AlderLake.ps1` | Adds a separate native MSVC release build and optional instrument and optimize modes for LLVM PGO. Checks Alder Lake support against the compiler's complete CPU list. Normal Cargo builds retain their existing settings. |

### Synthetic results

The AVX2 comparison used the exact baseline and final routines built with `rustc -O` on an AMD EPYC 9V74 cloud host. Each of seven alternating trials per version scanned the same 65,537-byte unaligned slices 600 times, including construction of the resulting run vector. The harness compared the complete returned ranges first. Sparse inputs changed one byte every 1,031 bytes, the single run was 21,000 bytes, and the alternating input changed every second byte. Results are milliseconds per 600 scans, shown as median [minimum, maximum].

| Input | Baseline | Updated |
| --- | ---: | ---: |
| Identical | 0.698 [0.687, 0.979] | 0.690 [0.678, 0.746] |
| Sparse | 1.174 [1.162, 1.298] | 0.796 [0.779, 0.855] |
| One long dirty run | 0.761 [0.746, 0.795] | 0.741 [0.717, 0.824] |
| Alternating | 207.033 [205.260, 232.467] | 33.199 [32.534, 33.352] |
| Dense | 0.809 [0.793, 0.828] | 0.720 [0.704, 0.730] |

The identical and single-run ranges overlap. The mask-only prototype regressed uniform workloads, and an equal-only group shortcut regressed long dirty spans in preliminary trials. Neither prototype was retained. The final implementation groups both uniform states. Larp's host transfer ranges and byte counts are unchanged.

DXC `cs_6_6`, entry `main`, `-HV 2021 -O3 -Qstrip_reflect -Qstrip_debug` produced 11,988 to 11,956 bytes at a 1,000,000-entry heap and 11,984 to 11,952 bytes at a 2,097,152-entry heap. These are DXIL sizes and static load counts. GPU machine instructions, cache traffic, register pressure and occupancy were unavailable. The integer optimizer tests establish emitted operations for the fixture. They do not measure shader throughput. The removed vector and scheduler computations were counted from the affected code paths. Process-wide allocations and scheduler throughput were not sampled.

Portable Rust validation passed 266 tests with 10 ignored across `larp-core`, `larp-formats`, `larp-game`, `larp-pe`, `larp-pipeline`, `larp-tracy`, and `larp-shader` with shader diagnostics. Two AVX2 tests extracted directly from `shadow.rs` passed in a release-mode Rust test binary on the AVX2 host. PowerShell parsed the build script and Rust reported `alderlake` in the Windows MSVC target CPU list. A native MSVC build, profile collection and D3D12 runtime were unavailable.

### Activation and target validation

Run on x64 Windows with the repository's Rust toolchain, MSVC and the Windows SDK.

```powershell
pwsh -NoProfile -File tools/build/Build-AlderLake.ps1
```

The build produces `target/alderlake/release/x86_64-pc-windows-msvc/release/larp.exe`. Use the usual replacement shader assets. Set `LARP_SHADER_REPLACE` explicitly to the absolute path of `target/shader-replace` if the executable is run outside the repository. To try PGO, install `rustup component add llvm-tools-preview`, invoke the script with `-Mode Instrument -ProfileDirectory <empty writable directory>`, set the printed `LLVM_PROFILE_FILE` pattern, and collect profiles with representative gameplay and a normal exit. Invoke the script again with `-Mode Optimize` and the same profile directory, source, toolchain and build options. Compare the resulting executable against both generic and unprofiled Alder Lake releases. Select the corresponding executable to revert.

For the packed geometry experiment, copy the normal `target/shader-replace` tree to a separate absolute directory. Compile `shaders/replace/b96880482a17f632.compute.hlsl` with DXC and the flags above, adding `-DLARP_PACKED_INDEX_HEADER_REUSE=1`. Build with `-DLARP_VIEW_HEAP_SIZE=1000000u` into `b96880482a17f632.compute.dxil` at the overlay root, and with `-DLARP_VIEW_HEAP_SIZE=2097152u` into `heap-2097152/b96880482a17f632.compute.dxil` within the overlay. Keep the companion metadata and other shaders from the normal tree. Set `LARP_SHADER_REPLACE` to the overlay for that run, then restore the normal shader path to revert.

Begin with generic builds of the baseline and this campaign using identical warm snapshots, Series X settings, `LARP_FRAME_RATE=30`, frame generation off and default worker settings. Test the Alder Lake binary, PGO binary and shader overlay in separate comparisons. Use [the existing benchmark harness](tools/measure/ANALYZE.md) with GPU timing disabled for primary captures. Record native rendered FPS, P95/P99/P99.9 frame times, CPU time, board power, energy per rendered frame, and temperature and fan telemetry where available. Validate split and duplicate command-list execution, DirectStorage under staging pressure, geometry during dense streaming, and long-session stability. Measure GPU instruction execution and memory traffic in separate diagnostic runs. No new frame limiter, CPU or GPU clock policy, VRAM policy, or queue protocol is introduced.

## NVIDIA rc.4 GPU efficiency integration

- `96635a0` merges the official NVIDIA `v1.3.1-rc.4` source at `68ab8ca4225e43c7211ad1c96bd2a43694b760ef` into the existing custom branch. The merge retains the typed cache validation and segmented keys, adopts upstream's flush-before-publication, and excludes the upstream diagnostic controls and the input-script path from warm manifest identity.
- `7c53f61` adds `LARP_CARD_TIMES=coarse` in `crates/larp-gpu/src/cardzones.rs`. It reuses already-fenced timestamp readbacks, records draws by render targets and title phase and keeps named compute work. The cap per title list is 255 marks versus 4,095 in full mode. The coarse path skips extra overhead-probe resolves and uses a single readback region. Submission ordering, fences and barriers follow the existing path.
- `47fa15e` and `aadb8c6` reject invalid resolved timestamp sequences and exclude incomplete GPU metrics from the offline frame summary while keeping the matching present and CPU data. The tests cover repeated valid ticks, backwards ticks, zero-filled readbacks, bad sentinel data, and an incomplete log window.

Coarse timing and full `LARP_CARD_TIMES=1` are optional diagnostic modes. Keep `LARP_GPU_TIMING` unset to retain deferred submission. The timings are sums of stretches on each queue. Graphics and compute can overlap, some work is unmarked, and fence landing and report-window boundaries differ. Treat them as attribution data and avoid summing them into per-frame critical-path times or using them for adaptive control. Copy-queue work has indirect wait attribution in this profiler. Unset `LARP_CARD_TIMES` for primary native frame-rate and board-power measurements.

The existing DLSS scale request is consumed at the title's frame reset. That path rebuilds render-size resources and recreates the upscaler context, and DLSS features are created for specific render and output dimensions. Automatic scaling and graphics-quality changes remain pending a native transition capture and validated native-frame timing. Ampere changes that need new profiling evidence, render-queue depth changes, VRS, async compute scheduling, residency retuning and new F10 controls are pending. Keep the 2560×1440 output, frame generation off and the existing 30 FPS cap for initial native captures once cooling is resolved.

Portable validation passed 322 Rust tests with 10 ignored, 3 extracted timing tests, 11 frame-report tests and 81 measurement tests. The native Windows target check stopped in `blake3` because `ml64.exe` is unavailable in the Linux workspace. No game launch, GPU stress test or power measurement was performed.

## Windows Alder Lake and Ampere implementation pass

The recovered cloud tip was `d7005d6735630d150aec0b7ce332463c824d40fb`. It
already includes the latest official Windows NVIDIA release, `v1.3.1-rc.4`
(`68ab8ca4225e43c7211ad1c96bd2a43694b760ef`), through merge `96635a0`.
The fork's documentation and main branches were also inspected. The local
RC3 installation and its separate source checkout were kept intact.
Development main at `e2123dc75c32af4c8ecf2e87f56f3d5c790072e0` gave 21
conflicted paths in a trial merge, including Streamline, scheduling,
manifest identity and shader lowering. The release-integrated fork remains
the baseline. The BCPack backport brought its prerequisite validation
changes rather than resolving conflicted decoder hunks by eye.

| Commit | Change and correctness argument | Expected effect |
| --- | --- | --- |
| `7721e31` | `crates/larp-formats/src/bcpack.rs` and its SIMD modules use the upstream #4764 decoder snapshot. Runtime AVX2/BMI2 selection retains the scalar fallback. The output comparison and parser tests exercise the decoder, and decoder source identity scopes the existing decoded store. | Lower CPU decode work on cache misses. No direct GPU workload reduction. |
| `7a3f2cf` | `crates/larp-shader/src/emit/bitcode/opt.rs::Module::simplify` evaluates an AND of disjoint nested constant masks to zero. A live use of the inner expression remains intact. Nonzero intersections retain the explicit wave-lane restriction. Shader source hashing invalidates incompatible translations. | Removes two ANDs when the inner mask is dead, or one when shared. Generated machine code, register pressure and GPU time remain unmeasured. |
| `de06a1e` | `crates/larp-gpu/src/host.rs::Host::copy_send_by` borrows directly from owned or borrowed upload sources. The same indexed planner builds the runs, with the same resources, offsets, barriers, signal and completion ordering. | Removes a temporary descriptor vector per nonempty owned upload batch. GPU copy volume is unchanged. |
| `6097206` | `dstorage/store.rs::Wanted::get_from` serves an opt-in RAM hit only for the current on-disk index location and exact archive path, using bytes that already passed the disk path's CRC. `dstorage/store/ram.rs::Cache` evicts in FIFO order and sees physical and commit headroom. Outstanding readers own their bytes. F10 Memory configures a restart-time budget, Off by default. | Avoids repeated disk-cache reads and CRC on validated RAM hits. Uploads and destination visibility still follow the existing path. |
| `4cd62aa` | `tools/measure/compare_ab.py::frames` reports dominant-chain ETW GPU-active coverage and P50/P95/P99 when every rendered present has a valid sample. The analyzer suppresses incomplete distributions. | Separates measured active-time evidence from frame intervals and asynchronous zone sums. Capture and runtime scheduling are unchanged. |

Offline validation ran 260 portable Rust tests and two isolated RAM-cache
tests, plus 82 measurement tests (one skipped) and 11 frame-report tests.
The Windows SDK compiled both default and packed-header variants of
`b96880482a17f632.compute.hlsl`. Neither HLSL variant was dispatched.
Windows Application Control stopped local Cargo-generated build scripts
with error 4551. A direct Node guardrail run lacked its Ruby prerequisite.
The fork reported Actions enabled but exposed no registered workflows or runs after the push. Native Windows tests and the release build therefore remain unverified. No game, GPU stress
test or settings change was performed.

### Remaining implementation gates

- **Rendering and Ampere.** Capture dominant passes with coarse
  `LARP_CARD_TIMES` and confirm queue overlap with ETW before pursuing
  register-pressure, texture-access, scheduling or occupancy changes.
  Full mask fusion was narrowed after the existing explicit wave-mask
  shape regression failed. Preserve AMD wave64 as well as Ampere wave32.
- **Ray tracing.** In `rt.rs::built` and `record_jobs`, count full builds,
  updates, rehydration, input copies and invalidation events. Reuse an
  acceleration structure only with authoritative geometry/instance write
  tracking, identical flags and fence-safe lifetimes. Address equality
  cannot establish unchanged geometry. Skip CPU culling or offload that
  adds readback synchronization until traces identify a cheaper data flow.
- **Alder Lake and NVMe.** Use the existing separate worker limits and
  efficient CPU-set policies first. Confirm p-core ready time, queue
  contention, decompression latency, cold load time and deadline misses.
  Keep speculative prefetch off until request reuse and I/O timelines
  justify it. Sweep RAM cache Off, 256 MiB and 1 GiB before allocating 8 GiB.
- **VRAM, descriptors and copies.** Measure heap growth, WDDM headroom, mip
  reuse and actual copy bytes before touching `cardmem::may_grow`, descriptor
  retention or GPU upload placement. Retain the native D3D12MA fallback,
  GPU completion checks and PSO identity. Avoid opening barriers merely
  because adjacent passes look similar.
- **Pacing, DLSS and adaptive rendering.** Start with native 30 FPS, FG Off,
  and fixed Series S/1080p and Series X/1440p configurations. Compare
  rendered and displayed timing independently. `dlss.rs::ask_scale` feeds
  a title reset which recreates size-dependent resources. The coarse sums
  are partial and overlap across queues. A live controller, VRS, queue
  changes, temporal pass reuse and additional F10 controls require valid
  per-frame evidence, history/resize checks and visual comparisons.
- **Thermals.** The previous RC3 capture did not characterize this branch.
  Keep the GPU cooling gate. Capture verified hotspot temperature
  separately from NVIDIA-SMI core temperature and compare joules per real
  frame. Treat 25 ms GPU time as an aspiration and 33.33 ms as the native
  frame deadline. Report no power or FPS gain without a controlled capture.
