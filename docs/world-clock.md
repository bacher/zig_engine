# The common world clock

The world-data service admits one simulation timeline for terrain and quarry task
deadlines. `world_clock.Time` expresses time as `u64` milliseconds and retains a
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

That task samples the OS awake clock at 1:1 speed and submits a coalesced absolute
simulation time. A single allocation-free mailbox slot holds the newest value;
the authority does not queue one request per millisecond or terrain tick. Rendering,
subscriptions and client counts do not drive it. An ordinary long renderer or authority
frame can leave work late while the independent time source continues running.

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
common clock and executor-local automatic quarry admission with the same mutex. A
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
Quarry admission is now bounded and event-driven on the service executor. Coordinated
overload slowdown and broader economy scheduling remain later work.

## Persistence and cadence

Save format 12 introduced global schema 2 in place of schema 1's terrain tick: `u16` schema 2,
`u64` milliseconds, and `u32` nanosecond remainder, exactly 14 little-endian bytes.
Remainders of 1,000,000 or more are invalid. Current format 15 retains this clock schema
and persistent quarry modes, and adds sparse delivery retirement; formats 1–14 are rejected by both base and WAL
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
