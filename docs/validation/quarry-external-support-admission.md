# Quarry external support admission

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

The new-registration check implements AC26's external final-empty condition. It reuses
the ordinary structural validator through a read-only completed-world view that masks
the candidate and existing quarry volumes as air. Terrain transfer and the material screen
use physical data. There is no stored certificate or change to per-cell manual mining.

Discovery is limited to the reverse 28-cell support envelope and uses chunk construction,
blueprint target-group, and warehouse claim indexes. Persisted discovery metadata is resolved
before root enumeration. Root-local validation keeps ordinary support windows and alternative
routes. A relevant virtual failure is compared with the same completed view and prior-quarry
air but the candidate physically present. Ordinary unsupported outcomes in both views are
already invalid; missing or clipped evidence stays unknown or inconclusive. Generated terrain is exempt. Known all-air candidates skip
external discovery and support checks.

Default ceilings are 1,024 distinct dependency chunks, 16,777,216 support reads, the shared
1,048,576 selection-cell ceiling for roots, and 8,192 validator cache entries per root.
Source selection retains its independent 256-chunk and 1,048,576-cell limits. Discovery
checks its chunk count before acquisition; additional support reads must fit the same
request-wide dependency set. Read and root-check counters cover both views and all retries
of that exact ordered command. That set and allowance survive dependency and capture waits and are released on success
or terminal refusal under the existing clean/subscribed/dirty/borrowed eviction rules.

Regressions use public threaded service commands and authoritative worker entry points:

- Generated versus constructed soil across the wrapped X and vertical chunk boundary.
- A cold persisted dependent, replayed refusal, and byte-identical terrain/player save data.
- Accepted blueprint targets and fulfilled cells still owned by simulation.
- Registered warehouse foundations even without terrain provenance metadata.
- Legal independent support, combined loss of alternatives across two quarry volumes,
  unrelated invalid legacy roots, and an all-air candidate with no support-read allowance.
- Clipped support routes, discovery/read/root ceilings, and retryable cold-read failure.
- An already unsupported pallet over sand, an already invalid legacy footprint, and a
  cold baseline dependency outside discovery that exhausts the cumulative read allowance.
- A fresh allowance for the following command and no proof work during a capture wait.
- Refusal before queued soil initialization, claims, inventory, or durable revisions.

The actual-registration work-counter fixture admits 2,048 generated stone cells in one
source chunk. With no constructed root it requires zero external material reads; with
one independently supported neighboring pallet it requires one root and two support
reads. Both cases discover 18 dependency chunk IDs and generate only the one selected
source chunk. This measures admission work, separately from persistence benchmarks.

Run the focused authority cases with
`zig build test-world-service -Dtest-filter='extraction external support' --summary all -j2`,
then the complete authority, blueprint, persistence, and broad application suites.
Intermediate/internal proof, interleavings, future-edit guards, certification, simplified
removal, and automatic mining are outside this change.
