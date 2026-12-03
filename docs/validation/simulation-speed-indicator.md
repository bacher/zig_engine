# Measured simulation speed and overload feedback

The ordinary voxel game now shows the global measured simulation speed and one
persistent warning per sustained overload episode. This completes the first quarry
prototype's software feedback scope under **SIM-07**. Both saved and ephemeral
entry points use the same HUD and independent clock producer. NPC graphics,
object panels and per-object wait explanations remain outside this slice.

## Measurement and presentation choices

The [clock contract](../world-clock.md#measured-speed-and-player-feedback) defines
the implementation. The existing 20 Hz producer measures the actual difference in
common clock values divided by admitted running awake time. It keeps sixteen
250 ms aggregate buckets, a 3.75–4-second trailing interval once full, after one
second of fresh samples. Per-mille measurement and whole-percent presentation are
prototype tuning choices. Rendering frequency and status polling add no samples.
Controlled-time advances have no inferred real-time speed.

Pause and discarded heartbeat gaps reset the average; resuming measures fresh time.
The normal engine loop updates before drawing, and the first update resumes the
prepared world clock when unpaused. The usual first visible unpaused state is
therefore
`Simulation speed: measuring...`; an existing pause says `Simulation paused`.
`Simulation starting...` is a pre-update fallback, explicitly exercised by rendering
before the fixture starts the clock. Reopen restores the common saved timeline
with fresh control/measurement state. Saves continue earning measured running time
because they do not stop the independent clock.

The bottom-left chip says `Simulation speed: 75%`, separately from rendering FPS.
Requested rate remains in diagnostics. An atomic 16-bit presentation value avoids
per-frame producer/mailbox locks, clock reads, allocations or authority requests.
There are no object scans or additional prerequisite checks. The existing
controller's 500/150 ms thresholds, two-second pressure window, five-second recovery
windows, 25% downsteps, 0.1× probes and 0.025× floor are unchanged prototype choices.

`Sustained simulation overload` is one persistent amber line. Its lifetime follows
the controller episode, independently of percent, including measured 100% and failed
full-speed probes. Pause/remeasurement retain an existing episode. A further healthy
window at 1× clears it without a recovery popup. No transient warning, repeated
toast, modal or render-owned notification timer is involved. The HUD never captures
input. Placement hints and the map reserve its bottom lane; tool feedback and the
crosshair retain their own positions.

## Focused verification

The clock, service and real ImGui application checks cover:

- Mixed actual rates and irregular heartbeat intervals: two seconds at 1× plus two
  at 0.5× measure 75%, identically for fine and sparse samples; replacement of the
  rolling window forgets earlier rates. Saturation measures actual advancement.
- Fresh-sample warm-up, both pause transitions, saved-time reopen, exactly one
  second of admitted heartbeat interval, a longer discarded gap, and explicit
  controlled intervals. A long renderer/authority stall with a live heartbeat
  still measures 100% with zero observers.
- Sustained processing lag while the sample still measures 100%, requested versus
  measured divergence, full-speed recovery probes and retained episode lifetime.
  Ten thousand atomic reads while both simulation-facing locks are held change
  neither common time nor the measurement cut.
- The production `initWorld` path for ephemeral, persistent and reopened worlds,
  reaching measured 100% without engine updates, client polling or render callbacks.
- The pre-update fallback and ordinary `onRender` output with warm-up, pause, 75%,
  100% with overload,
  failed/repeated probes and recovery: actual glyph counts verify complete labels,
  there is exactly one HUD window, and ImGui requests no mouse, keyboard or text
  capture. Input remains enabled during ordinary gameplay.
- On-screen glyphs and clip rectangles, readable font height, separation from
  placement/action hints, blueprint status, crosshair, map and pause menu at
  960×540, 1280×720, 2560×1440 at 2× DPI and 1600×900 at 1.25×, including a return
  from scaled to ordinary layout.
- Each expected HUD, placement preview, action message, blueprint status, crosshair,
  map and menu draw must have vertices before its bounds participate in separation
  checks. Missing geometry cannot pass through an uninitialized infinite bound.
- Requested rate, measured speed, lifecycle and episode for each harness report row
  come from one locked diagnostic cut. A regression supplies different diagnostic
  and HUD publication generations and checks running/paused reporting; gameplay
  keeps its independent atomic read. Restoring the old split read makes that
  regression fail with `expected .running, found .warming`.

At the review-fix freeze, the focused ReleaseSafe checks pass: **32 clock/service
checks with one opt-in measurement skip**, **16/16 HUD checks**, and **19/19 harness
regressions**. Imported checks overlap and should not be summed.

Reproduce focused checks and the normal build/full suite with:

```sh
zig build test-world-service -Doptimize=ReleaseSafe -Dtest-filter='world clock' -j3 --summary all
zig build test-app -Doptimize=ReleaseSafe -Dtest-filter='simulation HUD' -j3 --summary all
zig build test-quarry-workload -Doptimize=ReleaseSafe -j3 --summary all
zig build -j3 --summary all
zig build test -j3 --summary all
```

Restricted workspaces can add
`--global-cache-dir /private/tmp/zig-engine-overload-cache`.

An additional one-off probe rasterized the actual ImGui draw triangles with its
font atlas for visual inspection of normal, 75% overload, 100% probe and paused 2×
states. The retained image below is a **headless CPU raster on a neutral background**,
not an interactive game or GPU screenshot. It uses the ordinary `onRender` path
with real placement feedback and blueprint status; the temporary capture probe was
removed. Interactive 3D composition and physical monitor switching were not tested.

![Headless ImGui layout at 960 by 540, retaining overload at measured 100%](simulation-speed-indicator-hud.png)

## Constrained real-time run

The [raw log and complete command](simulation-speed-indicator-live.txt) use the
existing automatic quarry harness: 64 sites, 65,536 finite source cells, normal
18-second stone extraction and hauls, shipping 131,072 active-job / 16 MiB image
limits, one four-region observer and ordinary client edits. A test-only quota
allows one start/event examination per existing heartbeat for six awake seconds,
then removes itself. It does not change accepted durations or schedules.

The quota produces two downsteps to 0.562× before initial fill finishes. The
subsequent recovery shows the measurement following actual recent advancement.
This refreshed run follows the coherent-snapshot review fix; each row takes
requested rate, measured speed, lifecycle and episode from one locked diagnostic
snapshot, while gameplay continues using its atomic presentation value:

| Turnover wall time | Requested rate | Measured rate | Episode active |
| ---: | ---: | ---: | :---: |
| 3.606 s | 56.2% | 56.2% | Yes |
| 6.903 s | 66.2% | 60.9% | Yes |
| 12.648 s | 76.2% | 72.8% | Yes |
| 26.398 s | 100% | 97.4% | Yes |
| 28.432 s | 100% | 99.4% | Yes |
| 30.457 s | 100% | 100% | No |

Turnover advances **35.026 simulation seconds in 41.013 wall seconds** (85.4% over
the whole run), with no accelerated catch-up. That whole-run ratio differs from
the final healthy trailing average by design. The service starts 3,346 new tasks,
finishes 3,347 extraction phases and hands over 3,264 units. All **99 client edits** finish,
with 7.212 ms response p99. The final coherent save reopens **3,346 live jobs** at
**39,901 ms + 64,940 ns**, with identical canonical accepted-task bytes and checked
resource equations. The run passes **9/9 selected/imported checks**. It is shorter
than the 60-second periodic save cadence; periodic-save evidence remains in the
[controller validation](world-clock-overload.md).

## Reference hardware and remaining acceptance

The live run uses the same local **Mac16,5 / Apple M4 Max, 16 physical cores
(12 performance, 4 efficiency), 64 GB RAM, arm64 macOS 26.7.3, Zig 0.16.0
ReleaseFast** environment as the capacity baseline. Compilation is outside the
measured window; no rendering or concurrent heavy benchmark ran in that window.
The artificial quota demonstrates reduced service capacity and recovery; it does
not emulate the proposed reference PC.

The design target remains **100,000 simultaneously active work and delivery tasks
worldwide** on a **4–8-core gaming PC with 32 GB RAM**, ideally 16 GB. This focused
64-site run does not re-establish the earlier large quarry workload's capacity,
select reference CPU models or prove mixed production/construction throughput.
Representative task mixes, rendering/streaming contention, subsystem budgets and
relative production-rate tolerances remain **SIM-02/SIM-03** work. Future schedulers
must supply their own bounded overload evidence; the existing controller's queue,
deadline, save-exclusion and suspension-inference limits still apply.
