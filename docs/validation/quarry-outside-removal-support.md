# Quarry support for outside destructive edits

This report records the implementation before the format-10 cutover on 2026-12-01.
Current certification, client prediction, persistence rules, and replacements for permissive-save fixtures are in
[certified quarry extraction](certified-quarry-extraction.md). Historical validation totals
and behavior below describe that earlier stage.

Implemented 2026-12-01 for the outside-removal portion of R19/AC28.

Ordinary removals keep their current physical proof. An additional pass checks affected
outside constructed roots, accepted blueprint targets, and fulfilled simulation-owned
roots with every registered quarry treated as air. A surviving independent route permits
removal. For a failing root, restoring only the edited cell in the same virtual world
distinguishes new support loss from a known legacy defect. Missing, clipped, and other
incomplete evidence cannot establish that exception, including evidence hidden by an
ordinary material diagnostic.

The comparison preserves the edit-centered and root-centered 28-cell windows. Each added
validator retains at most 8,192 cache entries. A conservative chunk-index check skips the
extra pass when no claim intersects the edit window, and support probes inspect only the
read chunk's claims. There is no all-zone scan or expanded dependency envelope. Authority
continues loading persisted dependent metadata before enumeration through the existing
bounded edit dependency path.

Focused regressions cover:

- Two support routes, one within a quarry, with refusal of the final independent route.
  A third real route permits removal; a second quarry claim removes that alternative.
  No-site, distant-site, and nearby pending-site dispatch use the same guard.
- Accepted blueprint targets and fulfilled simulation-owned roots before terrain handback.
- A physically supported legacy root already invalid under quarry air, generated soil's
  exemption, surviving internal constructed roots, and ordinary mining within a claim.
- Unknown claim discovery, unknown platform evidence hidden by a material failure, and
  support searches clipped by the original edit window. Known missing data never becomes
  an existing-defect exception. When unknown and clipped branches coexist, both the
  post-edit and baseline comparison retain the retryable missing-data diagnostic. Loading
  an unknown independent foundation permits the edit and clears the client's error.
- Unchanged physical-read work and zero claim-bounds probes with a distant claim.
- Public cold save/reopen across a chunk boundary. Player command refusal replays without
  applying and becomes stale after acknowledgment; observer and legacy producer commands
  also refuse. Serialized terrain, claims, and player state remain unchanged. A newly
  added independent route permits removal and normal quarry mining still succeeds.
- Real player and observer tool predictions made before receiving the new claim.
  Authoritative refusal restores the support and the empty carried slot, and subsequent
  local attempts use the received guard.

Focused command:

```sh
zig build test-world test-world-service test-app -Dtest-filter='quarry outside removal' --summary all -j2
```

No save-format change or extraction certificate is introduced. The later
[internal-order guard](quarry-removal-orders.md) now maintains internal extraction-order
proofs and checks below-layer manual removals. Simplified extraction and automatic
simulation remain planned. Ordinary destruction checks remain active, and existing
registered warehouses keep their physical protections.
