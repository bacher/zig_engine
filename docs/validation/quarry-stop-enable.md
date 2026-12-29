# Quarry Stop and Enable

Choose Quarry from X to designate a quarry. Shift+X opens nearby work orders.
A discovered quarry is listed within 30 metres of its permanent bounds.
Empty quarries remain manageable without a
physical block to aim at. Each row shows identity, bounds and Enabled/Stopped,
with a reversible Stop/Enable button. The dialog consumes gameplay controls,
cancels unfinished holds, and requires held E/Mouse1 to be released before editing
can resume. Closing it retains pending command ownership without reopening it
when a late result arrives. Missing quarry data produces no actionable row.

New registrations are enabled. `Client.trySetQuarryEnabled` sends an explicit
value, typed quarry identity and captured viewpoint through the existing external
command ledger. Authority validates world session, kind, lifetime, existence and
wrapped bounds reach. Retries retain the original result until acknowledgment;
an old Stop replay cannot undo a later Enable. Reopen uses a fresh session and
saved state under the existing command contract.

`tryStartQuarryJob` checks the current enabled mode at new acceptance. A candidate
created before Stop, including one queued or retried afterward, cannot reserve a
warehouse or remove its source once Stop has committed. Accepted job replay is
recognized first. Existing extraction deadlines, slot release, cargo, incoming
promises and handover continue unchanged. Manual mining and all permanent claim
and structural checks remain active in either mode. The [automatic scheduler](automatic-quarry-scheduling.md)
uses this same gate and wakes retained opportunities on Enable. Cancellation, dismantling
and NPC rendering remain later work.

Mode changes allocate no authority storage, visit only the quarry's bounded claim
chunks, and leave frontier, occupied images, terrain and warehouse geometry alone.
Whole-quarry supply geometry keys use identity/bounds, so re-enabling a quarry
reuses the same candidates. Current near subscriptions receive a bounded zone
delta with claim metadata and no occupied cells. Surface subscriptions receive
only claim metadata. Neither path needs a terrain read or physical mesh rebuild
for a mode-only update. New interest and expired history use the existing baseline
path. Client metadata revisions prevent an older chunk or command result from
undoing a newer observed mode, and unreferenced late results cannot revive an
evicted quarry.

World format 14 introduced `ZGEXTR03` base records and `ZGEXDL02` incremental zone
updates. Format 15 retained them and rejected development formats 1–14 read-only.
A base record stores its
24-byte bounds, eight-byte mode revision and one-byte enabled value. An incremental
mode entry is 17 bytes and changes no occupied-chunk buffer. Appended bounds,
mode updates and cell images/tombstones share the existing terrain, player, time
and accepted-job WAL transaction. Capture manifests include the mode versions of
both appended and changed records. An older capture acknowledgment preserves a
newer toggle for the next save. Compaction and save-as retain the latest modes.
Restore validates mode fields and identities and continues accepted work while
keeping stopped quarries closed to new starts.

Focused checks cover real command and UI-button routing; modal and held input;
accepted extraction/haul through Stop and reopen; stale candidates and retries;
manual mining, structural support and permanent claims; exhausted quarries;
near/surface updates and leave/rejoin; unchanged geometry caches and occupied
buffers; overlapping saves, tombstones, allocation failures, malformed metadata,
torn WAL writes, compaction and save-as. Reach checks compare equivalent viewpoints
through wrapped trips of magnitude 2^61 before applying storage offsets. Repeated
nearby-list collection deduplicates current rows without a canonical full-claim
scan for each quarry. The validation commands are:

```sh
zig build test -Doptimize=ReleaseSafe -Dtest-filter='quarry mode' -j3 --summary all
zig build -j3 --summary all
zig build install test -Doptimize=ReleaseSafe -j3 --summary all
```
