# The common world clock

The world-data service admits one simulation timeline for terrain, automatic task
deadlines and player hand crafting. `world_clock.Time` expresses time as `u64` milliseconds and retains a
`u32` nanosecond remainder below one millisecond. Task timestamps can use its
`milliseconds` value without rounding every input interval. The remainder survives
saves, so frequent saves and reopenings cannot repeatedly discard fractional progress.

Terrain keeps its existing 60 Hz `u64` deadline units. The authority derives the current
terrain tick from the entire clock using integer arithmetic:

`floor((milliseconds * 1,000,000 + sub_ms_ns) * 60 / 1,000,000,000)`.

The intermediate arithmetic uses `u128`. The first tick begins at 16,666,667 ns;
three ticks take exactly 50 ms. No per-frame tick rounding, accumulated floating-point
conversion, or conversion of saved terrain deadlines is involved. Construction completion
ticks, terrain timers, and quarry soil deadlines retain those same units.

## One driver per mode

The game uses `WorldDataService.createRealtime` or `createPersistentRealtime`. Each
starts one independent clock task at 20 Hz. It starts paused through world restoration,
spawn recovery and scene setup. The game resumes it on the first engine update, after initial scene preparation. Closing or failing to open the world earns no progress.

That task samples the OS awake clock, normally at 1:1 speed, and submits a coalesced absolute
simulation time. A single allocation-free mailbox slot holds the newest value;
the authority does not queue one request per millisecond or terrain tick. Rendering,
subscriptions and client counts do not drive it. An ordinary long renderer or authority
frame can leave work late while the independent time source continues running.
The live overload controller below reduces future increments when runnable work
stays late. It never speeds the clock above 1:1.

`create` and `createPersistent` select controlled mode for headless callers and tests.
They start no live clock task. One caller supplies elapsed nanoseconds with `advanceBy`,
or an explicit simulation timestamp with `advanceTo`. Both enter the same coalesced
authority boundary as live sampling. Neither accepts an advance in live mode;
`LiveClockRunning` prevents two competing sources. Controlled elapsed intervals may
be arbitrarily long and are not interpreted as process suspension.
`advanceTo` rejects a noncanonical remainder with `InvalidClockTime` before changing
time or publishing an update, including while paused. It accepts remainders from
0 through 999,999 ns and never normalizes invalid input into a different timestamp.

`setClockPaused` shares the producer's mutex. A live pause admits the last running
partial sample before closing the gate. A resume resets the real-time baseline, with
no paused-time debt. Controlled advances while paused have no effect. Paused live
iterations skip sampling and mailbox locking; unchanged samples and repeated calls with
the same pause state leave the mailbox alone. A pause/resume transition also sends an
allocation-free wake when time is unchanged. The game pause callback fences both the
common clock and automatic dispatch from quarries and construction sites with the same mutex. A
non-pausing menu or map leaves the clock running. Exit pauses before the
final save; canceling exit resumes from that stopped time. Destruction cancels and
joins the live clock task before shutting down the authority and freeing its mailbox.

The engine's frame clock continues to serve movement, animations and UI. It does not
advance world time. Storage deadlines likewise remain on their existing real clock.

## Suspension detection and its limits

The live source discards an interval when **its own heartbeat gap exceeds one second**.
It establishes a new baseline once and continues at 1:1, without accelerated catch-up.
A gap of exactly one second still counts. A stalled renderer or authority alone does
not satisfy this test: the independent clock task must also have stopped running.

The source uses `std.Io.Clock.awake`, which excludes system sleep on the supported
Linux (`CLOCK_MONOTONIC`) and macOS (`CLOCK_UPTIME_RAW`) implementations. A debugger
stop or whole-process suspension longer than one second also stops the heartbeat and
is excluded on resume. A platform whose awake clock includes sleep falls back to the
same gap rule when that sleep exceeds one second.

This is a concrete prototype inference, not an OS notification of the exact stop time.
A debugger stop of one second or less is counted. Severe OS starvation or a clock
task denied execution for more than one second is indistinguishable from a process
stop and loses that interval. Discarding a gap also discards the adjacent running
fractions inside that sample. A debugger configured to stop only selected threads may
leave the clock task running. Ordinary slow frames have no duration cap, but an
environment that cannot schedule the independent task has these stated limits.
Quarry admission remains bounded and event-driven on the service executor. A clock
heartbeat gap also resets the overload observation window; it cannot earn pressure
or recovery credit for an interval the world did not run.

## Coordinated overload control

The live source now controls the common clock using a fixed-size executor summary.
The authority refreshes its checkpoint on each existing 50 ms clock wake. It also
publishes changed evidence at bounded deadline and scheduling pass boundaries,
before following client or publication work can occupy the executor. It reports
the earliest runnable quarry or construction deadline, the oldest runnable admission
from either scheduler, and its checkpoint using the latest producer stamp.
A future accepted deadline remains in the summary, allowing the source to notice
that it became due while the authority was stalled. Drained, replaced and known
blocked work cannot leave an obsolete positive summary until the next heartbeat.

Pressure is the maximum of three inexpensive ages:

- Accepted deadline lateness in **simulation milliseconds**, from the heap head.
- Waiting time of an individual runnable admission queue entry in **awake wall
  milliseconds**. Enqueues copy a cached coarse stamp. Servicing and requeueing an
  entry gives its next opportunity a new stamp; a coalesced wake does not. Continuous
  healthy turnover therefore does not accumulate age.
- A stale authority checkpoint in **awake wall milliseconds**, only while accepted
  work is due or admission has runnable work with ledger headroom.

The ready queues contain checks/discovery and admission opportunities, not proof
that every prerequisite has already passed. Known missing destinations, extraction
slots, read waits, failed preparation and retry waits leave those queues. Full
active-ledger capacity suppresses admission evidence, including its wake churn;
accepted due work remains observable. Counts of attempts, waiting objects and
capacity refusals do not control time. No object, source, job or command scan is
added, and enqueue stamping adds no clock read or lock. The producer reads one
bounded summary under the existing mailbox mutex. The executor compares the fixed
evidence with its cached publication without a clock read or lock; only a heartbeat
refresh or changed evidence takes the mailbox mutex, once per bounded pass rather
than per job. There is no additional polling task, watchdog deadline, per-operation
clock lock, client or renderer dependency.

The initial policy is deliberately coarse:

| Condition | Required running wall time | Action |
| --- | ---: | --- |
| Any age at least 500 ms | 2 seconds continuously | Multiply the requested rate by 0.75, rounding down; repeat only after another 2 seconds |
| Every age at most 150 ms | 5 seconds continuously | Probe with an additional 0.1×, capped at 1× |
| Every age at most 150 ms while already at 1× | A further 5 seconds | Clear the sustained-overload episode |
| Between the high and low thresholds | — | Reset both dwell windows; retain the rate and episode |

The minimum requested rate is **0.025×**. A failed final probe remains in the same
overload episode: health measured at 0.9× does not establish health at 1×. These
windows bound response and probing rather than promise a production-rate accuracy
or a universally optimal rate. Rates can probe and retreat under marginal capacity;
the latched episode avoids repeatedly reporting recovery during those probes.

Only future live intervals are scaled, with integer per-mille arithmetic and a
sub-nanosecond conversion remainder. The common saved time still retains its
nanosecond remainder below one millisecond. Accepted schedules, duration, payment,
cargo, obligations, bounded compensation and terrain's 60 Hz conversion are
unchanged. Unadvanced real time creates no catch-up debt. Controlled `advanceBy`
and `advanceTo` remain explicit simulation-time inputs and bypass this policy.

Capture preparation explicitly excludes its synchronous work before taking the
snapshot; source holds and final-save policy keep feedback excluded. Pause,
suspension and excluded save intervals reset both dwell windows and the baseline
used to age old queue/checkpoint stamps. A capture reset stays latched until the
producer consumes it, even if every source is released and ordinary feedback is
republished between adjacent heartbeats. These boundaries preserve the current
requested rate, then earn new recovery or pressure evidence after running resumes. Saving neither
pauses the independent time source nor changes real storage cadence. Reopen starts
paused at exactly the saved common time, with fresh 1× control state: rates,
episodes, wall stamps and quotas are not persisted.

`clockStatus()` exposes requested rate, the latched episode, the three current
ages, rate-change counters, pause state, common time and measured speed. Requested
rate is distinct from the measured advancement described below. The same locked
diagnostic cut includes a `View` with lifecycle, measured speed and episode state;
the workload report takes all clock fields from this one snapshot. The ordinary
game uses `clockView()`, a compact read-only atomic presentation value.

Visual progress uses `presentationMilliseconds()`, one atomic load of the latest
admitted common time's whole milliseconds. Restore initializes it before starting
the service; the existing controlled, live and pause transitions publish advances.
It follows slowdown and pause without sampling another clock or taking a producer
or mailbox lock. Its omitted remainder is always less than one millisecond; visual
readers cannot advance time or schedule simulation work.

Coverage is specific to the current quarry proxy. Queue-head age measures delayed
processing opportunities, not total time to finish discovery, establish supply
links or accept a job. Bootstrap, source-wake fanout and read/retry queues have no
individual age metric; a fully stalled authority is covered once a summary has
known runnable work or an accepted deadline becomes due. It cannot infer work
still hidden in an unprocessed registration command. Future production/building
schedulers must supply equivalent evidence. Current terrain timers are lazy grass
initialization/growth; their due status can include cold-data waits and does not
control slowdown. They still use the same slowed terrain time. Explicit preparation failures remain
diagnostics/retry problems. Work exceeding even the minimum rate can remain late;
the policy does not guarantee capacity on all machines or erase pending work.
The existing heartbeat suspension inference still applies under OS starvation.
See the [live validation and threshold evidence](validation/world-clock-overload.md).

## Measured speed and player feedback

The existing independent live producer measures actual common-clock advancement
against each admitted running awake interval. It subtracts the clock before and
after advancement, including the sub-millisecond remainder, rather than reporting
the controller's requested multiplier. Rendering, client counts, subscriptions and
status reads neither contribute samples nor change the result. The measurement
describes clock progress, not completed events or production-rate accuracy.

Sixteen fixed 250 ms buckets retain approximately four trailing running seconds
(3.75–4 seconds once full). Samples crossing a bucket boundary divide their actual
advancement proportionally with integer remainder retained in the remaining part;
the average weights real duration, not number of callbacks. No value is published
until one running second has been measured. These window and warm-up lengths are
prototype choices. The ratio is rounded to per-mille resolution and the HUD rounds
that to a whole percent. A new requested rate therefore differs from the displayed
average during a transition.

Pause transitions and a discarded heartbeat gap clear the measurement. Resume
warms up from fresh running time, without a zero-speed or overload inference from
the excluded interval. Startup and reopen remain paused through scene preparation;
reopen restores only saved common time, never an old speed sample or episode.
Save-feedback exclusions do not reset this average: the independent clock still
advances during saves, so that running time belongs in its measured speed.
Controlled `advanceBy`/`advanceTo` never invent a real-time speed.

The producer publishes lifecycle state, measured speed and the independent overload
latch in one atomic 16-bit `View`, also updated at pause transitions. `clockView()`
loads that immutable value without a clock/mailbox mutex, authority request, clock
read or allocation. The value is suitable for later client transport; it adds no
network protocol today. Measurement adds only bounded bucket arithmetic to the
existing heartbeat (at most five bucket parts for an admitted interval), with no
object scan, per-job work, new wake source or observer-dependent control.

Both persistent and ephemeral voxel gameplay show a small passive bottom-left chip:
`Simulation speed: 75%`. The normal loop updates before drawing, and its first
update resumes the prepared world clock when unpaused. The usual first visible
state in unpaused play is `Simulation speed: measuring...` until fresh samples are ready; an existing
pause instead says `Simulation paused`. `Simulation starting...` is a fallback if
drawn before that first update, exercised explicitly by the headless fixture.
Controlled fixtures say `Simulation time: controlled`. FPS remains in the separate
debug window; requested rate stays in diagnostics. Placement hints and the map
reserve the chip's bottom lane, and its font/layout follow the current ImGui DPI scale.

One persistent amber `Sustained simulation overload` line announces and retains each
controller episode. It can accompany measured 100%: sustained lag may have just
triggered a reduction, or the controller may be testing full speed. It remains
latched through failed probes, pauses and remeasurement until the existing five
healthy seconds at 1× clear the episode. There is no transient toast, modal, timer
that re-announces an episode, or recovery popup. It never captures gameplay input
or attributes the shortage to an individual object or hardware subsystem.
See [indicator validation](validation/simulation-speed-indicator.md).

## Persistence and cadence

Save format 12 introduced global schema 2 in place of schema 1's terrain tick: `u16` schema 2,
`u64` milliseconds, and `u32` nanosecond remainder, exactly 14 little-endian bytes.
Remainders of 1,000,000 or more are invalid. Format 16 retains this clock schema, persistent quarry modes and sparse delivery
retirement. Formats 1–15 are rejected by both base and WAL
version gates without migration or rewriting.

The authority copies its current clock into the existing capture job alongside terrain,
players, inventories, construction, warehouses and extraction zones. `worldTime()`
reports the newest admitted time; an executor still handling an earlier update can
capture an earlier coherent cut. Later time advances stay unsaved alongside later world
edits. WAL recovery and compaction retain the whole clock, including both sides of a
terrain tick boundary. No process-local sample, real-world epoch or offline duration
is saved or added on reopen.

Autosave still attempts every 60 seconds of monotonic real time while the world is
open, including pause. Compaction remains every 600 seconds; the overdue threshold
remains 180 seconds since the last durable acknowledgement while unsaved work exists.
Clock progress is unsaved work, and a time advance after capture cannot be cleared by
that older capture's acknowledgement. Pausing world time does not pause these storage
deadlines or change save-on-exit.

## Regression coverage

`zig build test-world-service -Dtest-filter='world clock'` covers the clock and its
service/format/storage boundaries:

- A 24-hour sequence of fractional frame inputs equals one bulk advance exactly and
  yields the expected 60 Hz count; individual nanoseconds straddle the first tick.
- Controlled five-second intervals count fully. A live heartbeat continues through
  a modeled five-second render gap; a 120-second heartbeat stop contributes no time.
- A real live service with no clients advances through a 1.2-second authority stall,
  retains one pending update, fences pause, rejects a competing controlled source,
  and joins its active driver on teardown.
- A controlled world saves and reopens without clients on either side of the first
  terrain tick, retaining the fractional remainder through WAL and base compaction.
- A delayed real WAL write retains its original clock, terrain timer and inventory
  cut while later time and mining progress continue. A later save/reopen retains
  the newer cut. A modeled torn multi-chunk WAL suffix restores the entire earlier
  clock/terrain/player cut, including the sub-millisecond remainder.
- The global decoder rejects old tick schema and invalid remainders. Base and WAL
  readers reject obsolete format-11 worlds read-only.
- Controlled admission rejects invalid remainders in idle, advanced and paused worlds
  without changing time, pending publications or queued requests. The last valid
  nanosecond below the millisecond boundary advances, saves and reopens normally.

Existing menu/map/exit tests exercise the game callback and preserve supported pause
modes. `zig build test-world-service test-quarry-scheduler -Dtest-filter='automatic quarry'`
also checks the realtime game constructor, preempted admission at pause, both restored
job phases, zero observers and stock-driven wakeup. The unit suspension cases inject
timestamps; they are not hardware sleep or debugger integration measurements.

Overload regressions cover exact rate conversion, brief and sustained delays,
threshold boundaries, the hysteresis band and floor, successful and failed recovery
probes, stale idle versus runnable checkpoints, future deadlines, save/pause/gap
window resets, unchanged accepted jobs, and controlled-mode inputs after slowdown.
Executor regressions drain ready work to a missing-destination wait, replace and
drain accepted deadlines, and enter/leave known deadline waits between heartbeats
before advancing only the live producer. A deadline only 1 ms in the future still
detects a genuinely stalled executor. An actual capture starts, releases every
source and completes between two samples with 1.95 s of prior bad dwell; the next
sample resets the dwell and queue-age baseline, then consumes a fresh full window.
FIFO tests distinguish an ageing entry from continuous service and coalesced wakes.
The opt-in live harness constrains actual start/event opportunities using the
existing heartbeat, automatically restores normal capacity, checks client edits,
and verifies coherent saved/reopened resources and canonical accepted schedules.

Hand crafting uses exact `Time` start/deadline values on this same timeline. The
accepted schedule adds 10 or 20 seconds without rounding the remainder. A due craft
settles before any use/cancel for that player at the same authority time. Saves retain
the schedule with its inventory and clock cut, so pauses and closed worlds earn no
progress. `zig build test-world-service test-app -Dtest-filter='hand craft'` covers
fixed fractional deadlines, cancellation and retry identities, terrain/construction/warehouse
races, coalesced observation and stale reconciliation, bounded deadlines and save/reopen.
