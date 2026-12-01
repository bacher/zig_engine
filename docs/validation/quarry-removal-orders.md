# Quarry extraction orders after destructive block edits

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

Implemented for the destructive-edit portion of R20–R21 / AC28–AC29. Ordinary physical
destruction remains active. Certification, the incompatible save cutoff, simplified
extraction, and automatic work remain separate work.

After ordinary checks, the shared client/authority edit path checks affected surviving
internal constructed roots in admission's least-support world. A single shared classifier
in `quarry_support.InternalView.Root` retains the root and lower cells in its own quarry,
masks its own peers and upper layers, and leaves every other quarry as air. Outside
support uses the completed logical world. Physical source identity, mining outcome,
inventory, immutable terrain, warehouse claims, and ownership still use their existing
physical reads and guards.

Only an external edit or a strictly lower edit in the same quarry can remove support
retained by this proof. Another quarry already masks the edited cell, and own-quarry
roots at or below it already exclude the cell or cannot read it. Thus ordinary top-down
mining adds no internal structural searches. A manually created lower hole is checked
against the current retained contents and every remaining top-down order. The same
positive-witness argument as [admission](quarry-intermediate-support-admission.md) applies
after a safe hole: lower contents remain fixed while a root survives, and allowed peer
or other-quarry additions cannot destroy its established support route.

An independent outside support is legal, but physical support through peers or another
quarry cannot replace it in the proof. Removing the dependent ends this obligation.
Internal roots require a positive witness; the outside guard's existing-defect comparison
does not apply to them. Unknown owner bounds and support data defer. Missing alternatives
hidden by an ordinary material diagnostic remain missing, with missing data ahead of
clipping. A known complete route passes despite incomplete unused alternatives.

Root discovery reuses constructed metadata and zone indexes in the edit's bounded chunk
window. The ordinary material dependency envelope filters validator passes; every internal
root gets a fresh cache capped at 8,192 entries and the intersection of its own and the
edit's 28-cell support windows. The authority's existing bounded metadata-loading path
resolves cold dependencies before enumeration. Bounds are returned by value through a
claim context independent of completed-reader wrappers; no pointer to rehashable zone or
terrain storage survives a read. There is no full-quarry scan, repeated admission, source
volume copy, expanded dependency region, or global zone iteration.

The writer audit found no additional material-removal bypass. Player, observer, and
legacy producer removals use the shared edit path; the legacy producer still cannot mine
simulation-owned zone cells. Indirect grass clearing/growth changes only dirt versus
grass, which have identical structural predicates. Soil timer updates do not change
material. Road formation/reversion changes slope metadata on occupied `custom` cells,
and ordinary support ignores that shape metadata. Blueprint boxes remain disjoint from
quarries; fulfillment adds a target already present in the completed world, and ownership
handoff preserves its material and provenance. Any future replacement that changes
structural material semantics will need a pre-commit proof as well.

Focused regressions cover:

- Physical success through a same-layer peer, with refusal of a future unsupported order.
  Another quarry's tempting route is masked; a real independent route is accepted.
- Completed blueprint alternatives before and after fulfillment, and external support
  becoming removable after its internal dependent is mined.
- Harmful and harmless manual lower-layer holes while an upper source remains. A small
  full-validator oracle enumerates all remaining top-down schedules after each hole and
  agrees with the root proof, including an independent alternative. The same tiny fixtures
  also run proposed lower-layer and external support removals through real `validateEdit`,
  comparing its result with every remaining schedule for a valid alternative and a route
  owned by another quarry. Immediate physical validation passes in all these cases.
- Unknown support and owner bounds, clipped proofs, missing-data priority, and resolution
  through a complete independent route without an internal legacy exception.
- Zero added physical reads for top-down and natural-only edits. Thirty distant constructed
  roots in the same large quarry, including a root just outside the exact edit envelope
  but inside a discovery chunk, leave local root collection and physical-read work unchanged.
- Public cold save/reopen across a chunk boundary for external and below-layer removals:
  refusal replays, acknowledged commands become stale, observer and client paths refuse,
  serialized terrain/metadata, zones, inventory and revisions stay unchanged, and mining
  the dependent permits the edit with exactly one inventory yield.
- Real player and observer predictions made before the claim arrives: authority refusal
  restores the source and empty carried slot; the installed claim then refuses locally.

```sh
zig build test-world test-world-service test-app -Dtest-filter='quarry removal orders' --summary all -j2
zig build test-world test-world-service test-app -Dtest-filter='quarry' --summary all -j2
zig build test-world-service -Dtest-filter='extraction' --summary all -j2
zig build --summary all -j2
```
