# Quarry external support admission

The new-registration check implements AC26's external final-empty condition. It reuses
the ordinary structural validator through a read-only completed-world view that masks
the candidate and existing quarry volumes as air. Terrain transfer and the material screen
use physical data. There is no stored certificate or change to per-cell manual mining.

Discovery is limited to the reverse 28-cell support envelope and uses chunk construction,
blueprint target-group, and warehouse claim indexes. Persisted discovery metadata is resolved
before root enumeration. Root-local validation keeps ordinary support windows and alternative
routes; each root's changed-read evidence distinguishes actual candidate influence from an
unchanged pre-existing failure. Generated terrain is exempt. Known all-air candidates skip
external discovery and support checks.

Default ceilings are 1,024 distinct dependency chunks, 16,777,216 support reads, the shared
1,048,576 selection-cell ceiling for roots, and 8,192 validator cache entries per root.
Source selection retains its independent 256-chunk and 1,048,576-cell limits. Discovery
checks its chunk count before acquisition; additional support reads must fit the same
request-wide dependency set. That set survives dependency waits and is released on success
or terminal refusal under the existing clean/subscribed/dirty/borrowed eviction rules.

Regressions use public threaded service commands and authoritative worker entry points:

- Generated versus constructed soil across the wrapped X and vertical chunk boundary.
- A cold persisted dependent, replayed refusal, and byte-identical terrain/player save data.
- Accepted blueprint targets and fulfilled cells still owned by simulation.
- Registered warehouse foundations even without terrain provenance metadata.
- Legal independent support, combined loss of alternatives across two quarry volumes,
  unrelated invalid legacy roots, and an all-air candidate with no support-read allowance.
- Clipped support routes, discovery/read/root ceilings, and retryable cold-read failure.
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
