# Automatic quarry scheduling

Normal controlled and realtime world-data services now schedule real quarry-to-warehouse
jobs. Ordinary enabled quarry and warehouse registrations are sufficient; no client start
command, simulation subscription or injected job is needed. The game no longer launches
the dirt put/remove demo. Client job baselines/updates, overload UI, finite food, pathfinding
and NPC graphics remain later milestones. World format 14 is unchanged.

The executor owns `quarry_scheduler.zig`. It retains the current top layer, a monotonic
horizontal discovery cursor and source queues grouped by yielded material. Each visit
examines at most eight new cells and attempts at most one admission, then gives the next
quarry a turn. A layer is discovered once and retained across starts. Demand for another
material in that layer can proceed; undemanded upper cells remain in place even when a
lower material is requested. Every attempt calls `tryStartQuarryJob`, which checks the
physical source, current yield, enabled mode, current highest layer, shared extraction
limit, destination constraints and delivery headroom before committing source removal,
cargo and reservation together.

Warehouse records retain demand while unmatched. Incrementally built reverse supply links
wake only quarries within whole-object supply range. Stock withdrawals, a new destination,
material changes, Enable and reopening active capacity reconsider affected opportunities.
Source edits/top changes, quarry Enable, extraction-slot release and delivery-retention
headroom release supply the other wakes. Geometry caches are invalidated lazily. A new
registration can request a bounded pass over registered objects; there is no full-world
search or terrain regeneration to discover work. Repeated events coalesce without resetting
a partial fanout, and changes during linking are incorporated before it sleeps.

A scheduler turn permits 256 examination units and 16 successful starts. Units include
queue visits, layer cells, supply pairs and wake fanout. At most 128 due phase events run
before the command batch and another 128 after other executor work, followed by admission.
Retained queue membership survives exhaustion of either budget. Quarries rotate rather
than draining a hot site's offers first. The first successful transaction consumes scarce
demand; fairness guarantees turns, with no equal-share reservation policy. The existing
start preflight and supply-cache selection retain their own authority bounds; these
scheduler limits do not establish the sustainable workload or implement clock slowdown.

Cold dependencies, allocation/transient-read failures and retained-delivery capacity waits
have separate queues. Cold reads are asynchronous background dependencies: an unaccepted
opportunity cannot block unrelated ready admissions or become a final-save obligation.
Read completion wakes cold work. Failed preparation retries through a 100 ms wall-clock
watchdog; healthy unmatched and capacity-blocked work never polls. Permanent failures wait
for relevant changes or reopening. Unfinished accepted jobs keep priority and their fixed
common-clock deadlines, including after quarry/destination Stop or active capacity reduction.
The existing 4,096 retained-delivery cap remains in force.

Pause, startup, exit and teardown fence new starts with the same synchronized gate used by
the world clock. A start preempted before that gate must recheck it. Already committed jobs
retain their cargo and schedule. Resume creates no offline time debt. Restore rebuilds
opportunities from registered objects and job-derived slots/deadlines, then discovers only
registered top-layer cells. Existing full-volume quarry integrity validation during restore
is unchanged. Zero observers follow the same path.

The shared executor orders player and automatic commits. Once automatic acceptance removes
a source, a later manual request sees protected air and cannot acquire its cargo. A manual
removal that commits first invalidates the retained opportunity; the scheduler rechecks it
and moves on without duplicating the yield. Checked manual edits below the automatic layer
remain supported. No speculative match owns a block or destination reservation.

Accounting regressions use an explicit private `manual_fixture` constructor so they can
exercise exact job IDs and transaction cuts. New normal-mode headless cases use ordinary
constructors, registration and demand, covering:

- Both phases and stopped/full restoration with zero observers, followed by stock withdrawal.
- Two quarries competing for one demand unit; source conflicts and no duplicate incoming.
- Mixed upper materials, requested lower ore, checked below-layer edits and slot release.
- New warehouses, material changes, Stop/Enable and reopening active capacity.
- Sixty-five registered sites including a quiet region, bounded turns, and unchanged idle
  examination/attempt counters across common-clock ticks.
- Retention refusal and wake at handover; allocator failures without lost sources or busy
  retry; changes during incremental linking and continuously coalesced fanout.
- A paused start preempted before admission, final save, and successful resume.
- A stalled persisted read alongside a resident ready source and player command; final
  draining with that unaccepted read outstanding, and joined teardown.
- Transient disk failure followed by bounded retry and exactly one real acceptance.

Validation on 2026-12-02 uses the warm Zig cache. The normal game build passed. The
automatic-only Debug run passed 24/24 tests; the final broader ReleaseSafe quarry run
passed 152/152, including the realtime game-constructor scenario. The full build/test
command below is the final regression check:

```sh
zig build -j2
zig build test-world-service test-quarry-scheduler -Dtest-filter='automatic quarry' -j2 --summary all
zig build test-world-service test-quarry-scheduler -Doptimize=ReleaseSafe -Dtest-filter=quarry -j3 --summary all
zig build install test -Doptimize=ReleaseSafe -j3 --summary all
```
