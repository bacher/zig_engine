# Common-clock overload control

The real automatic quarry service now slows the shared world clock when accepted
deadlines or runnable processing opportunities stay late. It returns to 1× through
capacity probes and preserves time lost during slowdown as an actual reduction in
world progress. Accepted jobs, food costs, cargo and reservations are unchanged.
The subsequent [measured-speed feedback slice](simulation-speed-indicator.md) adds
the passive gameplay HUD using cheap aggregate status and an independent average.

The [operational contract](../world-clock.md#coordinated-overload-control) describes
the indicators, integer rates, gates, hysteresis and coverage limits. Initial high
and low thresholds are **500 / 150 ms**, with **2 s** pressure and **5 s** recovery
windows. A downstep multiplies the current rate by 0.75; a probe adds 0.1×. The
floor is 0.025×, and a full healthy window **at 1×** is required to clear an episode.
The thresholds are prototype choices, not a full-economy or target-PC guarantee.

## Why these signals

The historical [production-capacity evidence](worldwide-active-capacity.md) is the
baseline: two three-minute windows retained at least 129,660 active jobs, processed
about 4,490 handovers per simulation second, and had at most 109 ms processed-event
age. Yet they made over 22 million capacity refusals each, about 28 per handover.
Those counts describe full-ledger wake churn, not inability to service due work.
The synchronized run briefly exposed 10,800 due events while maximum processed age
was only 78 ms. Backlog count and continuous queue nonemptiness would misclassify
those healthy cases.

The new controller reads the earliest accepted deadline, the oldest two FIFO-ready
heads and one authority checkpoint. High lateness must remain high for two running
wall seconds; the 500 ms boundary leaves substantial room above those historical
burst/save ages. Individual queue stamps stop continuous healthy turnover from
accumulating delay. Headroom filtering prevents full-ledger churn from becoming
admission pressure. Already known resource, slot, read and retry waits are absent
from these ready heads. Unchecked prerequisites remain runnable checks; this is a
processing-opportunity signal, not a promise that a task can pay and start.

The independent clock can detect stale authority feedback once known work is
runnable, including a future accepted deadline becoming due. A blueprint authority
gate retains evidence of waiting quarry opportunities. Capture preparation, pinned
save sources, final-save policy, pause and whole-process suspension have their own
exclusion/reset boundary. They do not earn pressure or recovery time.

There are no new scans or periodic wake sources. Ready enqueues copy a coarse
caller-supplied stamp without reading a clock or taking a lock. An executor summary
refreshes its checkpoint on each ordinary 20 Hz heartbeat, and changed fixed-size
evidence is republished at bounded deadline/scheduling pass boundaries before
client/publication work. Unchanged evidence needs no lock, changed evidence reuses
the latest producer stamp without another clock read, and neither path adds a
per-job lock. Capture resets remain latched until sampled even if a complete
capture fits between heartbeats. Controlled-time callers continue to supply their
complete explicit simulation intervals.

## Live admission pressure and recovery

The [admission run](world-clock-overload-admission.txt) uses the existing real dense
quarry workload with 64 sites, 65,536 finite source cells, ordinary 18-second stone
extraction, normal hauls and a four-region client. A test-only quota grants one
accepted start and one due-event examination per existing 50 ms heartbeat, then
removes itself after **6 awake wall seconds**. It neither sleeps the authority nor
inserts accepted jobs, rewrites schedules or changes production durations.

Fill completes in **6.060 wall seconds**, with **3,264 accepted jobs** and two rate
reductions to **0.562×**. The common clock is still below five simulation seconds;
the first extraction cannot be due before second 18. This exercises runnable
admission pressure independently of accepted-deadline backlog. After relief the
controller makes five upward probes. It first reaches 1× with the episode still
latched, and clears it after the additional healthy full-speed dwell, **30.423 wall
seconds** into turnover.

Turnover advances **45.014 simulation seconds in 50.995 wall seconds**, leaving
**5.981 seconds unadvanced** in that window. Its final samples run at 1×; no later
acceleration repays the difference. The service makes 6,432 new starts and 3,914
handovers. All **962 client edits** complete, including the initial 512-command
burst and 256 `Busy` retries; response p99 is **16.928 ms**. Quiet samples produce
zero scheduler examinations. Every resource cut is checked, and the exact paused
save reopens with **5,782 live jobs**, the same common time and byte-identical
canonical accepted-task state.

## Accepted-deadline pressure and recovery

The [due-work run](world-clock-overload-due.txt) fills 128 real sites normally,
then applies the same one-start/one-event heartbeat quota for **35 awake wall
seconds** during turnover. All **6,528 initial jobs** retain their actual 18-second
extraction schedules. No due-age value is injected into the controller.

The first 15-second samples remain healthy at 1×. At 20.244 wall seconds, there
are 6,485 due events and 2,261 ms of simulation lateness; the full pressure dwell
has not yet completed. Sustained age then causes eight reductions to **0.099×**.
Sampled due age reaches **7,549 ms**, while admission and authority ages remain at
most **55 ms**. This isolates accepted-deadline pressure from an old service
checkpoint or admission backlog. Maximum age when actually processing an event is
**7,759 ms**.

After automatic relief, the normal executor drains the retained obligations and
resumes ordinary acceptance. Ten upward probes reach 1×; the extra healthy window
clears the same episode at **90.396 wall seconds**. Turnover advances **65.011
simulation seconds in 97.016 wall seconds**, leaving **32.005 seconds unadvanced**.
The later full-speed samples stay at 1×. Processing already accepted overdue events
after relief is necessary obligation service; it does not advance time above 1×.

The service accepts **18,232 new jobs**, completes **19,098 extraction phases** and
hands over **11,960 units** during turnover. All **1,162 client edits** complete,
with **14.658 ms** response p99 and 256 burst-related `Busy` retries. The ordinary
60-wall-second periodic save completes while world time is slowed, rather than
waiting for 60 simulation seconds. The final explicit cut reaches durable sequence
4 and reopens **12,800 live jobs**, the exact fractional common time and canonical
accepted-task bytes, with every resource equation checked. There are no preparation
failures or discarded accepted tasks.

## Healthy distributed load and waits

The [healthy control](world-clock-overload-healthy.txt) repeats the #99 geometry and
shipping bounds: **2,304 sites**, **131,072 active-job cap**, 16 MiB task-image cap,
45-second causal warmup with a 30-second enable spread, one four-region observer,
ordinary client edits and a 60-wall-second save. No capacity quota is installed.
The earlier two three-minute windows supply the longer baseline; this focused
**65-second** turnover window checks the new controller under the same load shape.

| Healthy turnover | Result |
| --- | ---: |
| Simulation / wall seconds | 65.050 / 65.065 |
| Minimum / final requested rate | 1× / 1× |
| Rate reductions / overload episodes | 0 / 0 |
| Exact minimum / maximum active jobs | 129,971 / 131,072 |
| New starts / handovers | 317,140 / 317,151 |
| Maximum processed-event age | 111 ms |
| Sampled control due / admission / authority age | 114 / 61 / 59 ms |
| Hard-cap refusals | 8,071,641 |
| Client edits completed / response p99 | 1,162 / 17.224 ms |
| Turnover process CPU | 14.436 s |

The controller stays healthy through the normal replacement waves and periodic
capture, despite cap churn. The exact paused cut reopens **131,061 live jobs** at
**110,067 ms + 725,334 ns**, with identical canonical task bytes and resources.
Tracked peak is **606,849,644 bytes**, including capture/reopen; runner MaxRSS is
721M. Timing-dependent starts, CPU and latency are not a causal before/after
performance comparison with the older, longer windows.

The [live wait check](world-clock-overload-waits.txt) separately runs empty,
missing-destination and full-active-ledger worlds for three wall seconds each,
with no task observers. Each stays at **1×**, records **zero reductions** and
performs **zero additional scheduler examinations**. Process CPU is **1.056 / 1.234 /
1.232 ms** respectively. The full-ledger case retains its one accepted obligation
and two initial capacity refusals without retrying on clock ticks. Short sampled
simulation intervals have up to one heartbeat of endpoint quantization; the driver
itself never admits more than the awake interval at 1×.

## Scope and limitations

These native arm64 macOS / Zig 0.16.0 ReleaseFast runs use the same local M4 Max
environment as the capacity baseline, without rendering. Compilation is outside
the measured windows and listed separately in each raw summary. The constrained
cases model reduced runnable service capacity, rather than claiming to emulate a
particular CPU, disk or target PC. The ordinary executor still serves client edits,
saves, automatic acceptance, phase transitions and publication.

The present proxy covers quarry extraction and hauling. No mixed production chain
or construction throughput claim follows. Queue ages do not measure total time to
finish incremental discovery or wake fanout; those stages and read/retry queues
have no per-item age metric. Unprocessed registration commands can hide work until
the authority sees it. Known preparation failures use diagnostics/retries rather
than global slowdown. At the rate floor, a machine may still have insufficient
capacity. Suspension inference retains its documented OS-starvation limitation.

No controller state is saved. Reopen starts paused at the exact saved timeline and
fresh 1×; persistent tasks retain their schedules. Real autosave, compaction and
overdue-save deadlines remain independent of the simulation rate.

## Reproduction and checks

Each raw log includes its complete command. The two test-only workload options are
`-Dquarry-pressure-ms=N` and `-Dquarry-pressure-before-fill=true`; they require live
mode and default off. Without the second option, the quota starts at turnover,
after the ordinary fill and initial durable cut. It expires on awake wall time,
using the existing heartbeat, and all quota code is absent from application builds.

Deterministic checks cover scaling/remainders and terrain conversion, explicit-time
inputs, high/low thresholds, short bursts, the hysteresis band, rate floor, successful
and failed final probes, future due deadlines and stale idle/runnable checkpoints.
They reset pressure/recovery windows at save, pause and heartbeat-gap boundaries,
retain accepted paid schedules and cargo, and distinguish aged FIFO entries from
coalesced wakes, served entries and blocked waits. The live harness checks exact
resource equations, normal command retry/accounting, coherent capture and canonical
paused restore.

Four additional regressions reproduce the two review interleavings and deadline
variants. A real scheduler drains its only ready quarry to a missing-destination
wait between heartbeats, then only the producer advances for three seconds. Real
accepted work replaces extraction with a future arrival, enters/leaves a known
deadline wait, and drains its last arrival without leaving stale positive evidence.
A newly published deadline only 1 ms in the future still detects a genuine executor
stall. Finally, an actual capture begins, releases all source holds and completes
between adjacent samples after 1.95 s of bad dwell. The next sample consumes the
latched reset, clears both dwell windows and the old queue-age baseline; continued
pressure subsequently needs a fresh full dwell. All four fail on the reviewed
`e320982` implementation and pass with the feedback/capture fixes.

At the controller code/evidence freeze for #100, focused checks passed:

```sh
zig build test-world-service -Doptimize=ReleaseSafe \
  -Dtest-filter='world clock' -j3 --summary all
zig build test-quarry-scheduler test-quarry-workload \
  -Doptimize=ReleaseSafe -j3 --summary all
```

The clock/service run passes **29 checks**, with the opt-in ReleaseFast wait
measurement skipped in ReleaseSafe. The scheduler/harness run passes **327/327**
checks, including 18 workload regressions. Each live measurement command passes
its **9/9** selected/imported checks. Imported checks overlap; these counts should
not be summed. Formatting, `git diff --check`, changed-document local links and
exactly one EOF newline in every measured log are checked.
The normal Debug build also passes **25/25 steps** (`zig build -j3 --summary all`).

In a restricted workspace, supply a writable global cache such as
`--global-cache-dir /private/tmp/zig-engine-overload-cache`.
