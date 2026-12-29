# World persistence format contract

This is the normative format reference for the
[world-persistence feature spec](../features/world-persistence.md). It contains the existing
binary layouts, encoding rules, compatibility policy, checksums, and metadata bounds
for format 30. The base and every WAL segment must use format 30. The reader
rejects earlier development formats.
Version 16 adds timed warehouse-to-construction deliveries in the warehouse image.
Version 15 replaces the contiguous completed-delivery frontier with a sparse active
ledger, monotonic next ID and cumulative retired count, and removes the terminal flag.
Version 14 adds persistent enabled/stopped quarry modes and separate incremental mode updates.
Version 13 adds typed quarry cargo and extraction/haul schedules to the warehouse image.
Version 12 stores the common millisecond clock and its sub-millisecond remainder.
Version 11 journals incremental zone chunks and append-only permanent bounds.
Version 10 introduced fully admitted quarries and their extraction guarantee across
all writers. Its `ZGEXTR02` zone image omitted the obsolete resource-mask byte; format 14
replaces it with `ZGEXTR03` while preserving the certification guarantee.
Version 9 adds extraction zone claims and owned cells to the shared snapshot. Version 8 added
warehouse registrations, stock, accepted delivery cargo and capacity promises, and pallet
material 23. Construction ownership transfers, retained
materializing instances and grass-initialization obligations retain their current semantics.
No migration or historical ruleset is provided.
All R/Q identifiers refer to that feature spec;
requirement and acceptance-criterion IDs remain there. Runtime ownership, cancellation,
recovery procedures, and platform durability remain in the feature spec.

## Large-File Format and Arithmetic

The initial format uses the following widths; no 4-GiB save-size preflight is required.

| Field | Serialized width |
| --- | --- |
| Chunk ID | u32, unchanged from the world layout |
| Absolute file offset, including chunk index and WAL positions | u64 |
| Declared base-file size; aggregate section/index/transaction byte length | u64 |
| Aggregate counts, including chunk-index entries, WAL records, and players | u64 |
| Bounded individual chunk-record, block-payload, and metadata-section byte lengths | u32 |
| Block type and literal RLE count | u8, unchanged |

Each on-disk chunk index entry is exactly 12 bytes: a u32 chunk ID followed by a u64
absolute offset from the beginning of the base file, with no native alignment padding.
Bounded per-chunk lengths do not limit the combined file size. Their totals must fit the
individual record framing; enforce codec-specific bounds before allocation. Other bounded
record fields retain explicitly specified widths when the exact section layouts are frozen.

The current world layout permits 2^32 distinct chunks. IDs fit u32, but their count needs
u64. Widen operands before computing dimension products, count * entry_size, or accumulated
output lengths. Use checked u64 arithmetic for file extents, WAL commit boundaries, read/
write cursors, and compaction accounting. Validate a range using offset <= file_size and
length <= file_size - offset (or an equivalent checked addition), including nested sections.
Do not increment a u32 chunk ID as a loop counter past its maximum value.

Keep file positions separate from in-buffer indices. Check conversions to usize and any
signed or narrower platform file-offset type; neither truncation nor floating-point size
accounting is valid. Stream payloads/checksums in bounded buffers, and check index/cache
allocation arithmetic and resource limits separately from on-disk sizes. Large-file support
does not require loading the entire file into memory. Report platform/filesystem limits and
I/O failures through the existing save/load failure paths without discarding durable files.

## Enum IDs and Reader Compatibility

Use explicit material enum values rather than relying on declaration order, and numeric u8
codec IDs as assigned below.
Keep air at 0 and custom-cell storage at 255. The current application also has a placement-only
adaptive-road material; existing behavior stores those cells as custom plus metadata, not as
the placement selector. Preserve that distinction in the encoder.

Each base/WAL file records the version it was written with. Engine constants define
`current_write_version` and `minimum_readable_version`. Accept only the supported inclusive
range, with actual decoding support for every accepted version. These are distinct from
snapshot sequences, world ticks, and generator versions. The minimum is an engine support
policy; a second per-file version field is not required for this initial design.

The current writer and minimum reader both use version 30. A version bump alone does
not implement compatibility: incompatible changes must also raise the minimum unless
the engine supplies every required older decoding path. Pre-release development saves
have no migration or backward-compatibility commitment.

All accepted file encodings map to the same current gameplay logic. The reader does not
select a historical ruleset from a save or an individual blueprint. A sufficiently incompatible
gameplay change also advances the write version and raises the minimum to exclude old worlds,
even when record layouts are unchanged. This world-level gate covers saved blueprint definitions
and unfinished instances without independent rule-version fields or migration.

Raw-resource IDs 16–19 qualify as carried items and warehouse cargo using the existing
material bytes and inventory schema 1. The extension originally landed in format 9;
format 15 retains those values and the certified-quarry guarantees introduced in format 10.

Format 30 assigns material ID 31 to the sapling in player inventory, workbench output
and paid batches, warehouse stock and freight cargo. These records store the ID in
their existing one-byte material fields.

Validate material membership before publishing a typed chunk. Accepted raw IDs are
0–6, 8–20, 23–28, 30 (living trunk), 31 (planted sapling), and 255 (custom cell).
Living trunks, saplings and leaves require matching tree metadata. The chunk use
of ID 31 requires a sapling descriptor with a nonzero planted lifetime. Material
ID 31 remains available as a carried or stored item. ID 9 is the ordinary log material.
Raw and RLE decoding must yield exactly 32,768 bytes
including implicit trailing air, then metadata validation scans every material byte.
Checksums and version compatibility do not replace material membership validation.

Verify the one-byte `BlockType` layout and array size at compile time and preserve required
alignment and ownership. The live chunk must own its decoded buffer rather than referring
to recycled I/O scratch storage. Custom metadata must match byte-255 cells exactly before
the owned buffer is reinterpreted in x-fast `[z][y][x]` order.

## Section Compatibility and Extensions

All serialized integers use little-endian encoding and explicit widths. Section layouts are
wire contracts, not native Zig structs: omit compiler padding and serialize each field in
the defined order. Each metadata section has this confirmed layout:

| Field, in order | Encoding |
|---|---|
| Section type | u16 |
| Section schema version | u16 |
| Section flags | u8 |
| Payload length, excluding header | u32 |
| Payload | Declared number of bytes |

The header is exactly 9 bytes. Flag bit 0 means required; other bits are reserved and
initially zero. Initial section schema versions are 1, with these stable type assignments:

| Section type | Meaning |
|---|---|
| 0 | Invalid/reserved |
| 1 | Custom-block records |
| 2 | Construction markers |
| 3 | Pending transformations |
| 4 | Placed food crate state |
| 5 | Catalog tree descriptors |

Each type uses required flag 1. Emit sections once each, in ascending type order.
Emit section 5 even when its record count is zero. Sections 1–4 can be omitted for
empty collections. A custom cell or food crate requires its corresponding section. The enclosing metadata
payload length determines the end; there is no terminator or section count. Payload schemas
and their derived byte limits are defined under Metadata Semantics and Size Bounds.

Each metadata section identifies its type and schema version, declares whether it is required
or optional, and gives its payload byte length. Parse known supported sections with their
declared schema and require exact payload consumption. Unknown types or unsupported schema
versions fail when required. Only sections explicitly defined as optional and safe to ignore
may be skipped; length framing alone is not permission to discard unknown state. A section's
schema defines whether absence is allowed and the resulting defaults; do not invent defaults
for missing required gameplay data.

Even skipped payloads remain within validated section/record bounds and enclosing checksum
coverage. Check their lengths before seeking/advancing. Optionality is a format compatibility
promise that gameplay remains valid without interpreting that extension; it is not a general
guarantee of lossless preservation of unknown data when rewriting saves. Custom-block types
are required semantic data and must be recognized; material validation does not
permit skipping unknown custom payloads or guessing their sizes.

The file-version gate runs before section interpretation. An older engine still rejects a
newer overall save version even if that file's new sections happen to be optional. An updated
engine may read supported older schemas or skip permitted optional extensions, but must never
apply a new interpretation to old bytes without explicit version-aware decoding. Incompatible
changes follow R49's minimum-readable-version policy.

## Initial Block Encoding

Use standard byte-pair RLE or raw bytes only, with numeric u8 codec IDs:

| Codec ID | Meaning |
|---|---|
| 0 | Raw: exactly 32,768 block bytes |
| 1 | Standard RLE: `(u8 material, u8 count)` pairs |
| 2-255 | Reserved; reject at per-record dispatch |

Flatten blocks in x-fast `[z][y][x]` order;
there are exactly 32,768 cells. Standard emits a material byte and a literal count in 1-255
for each run fragment. Adjacent fragments may have the same material when splitting a long
run. Zero is never a count/sentinel. The explicit payload length delimits the pairs.

Standard may omit trailing air; the decoder initializes the remainder to air. A zero-byte
standard payload denotes an all-air chunk, still an explicit override when indexed. Validate
that payload length is even and the sum of counts does not exceed 32,768; explicit cells plus
implicit trailing air must fill the chunk exactly. Raw requires all 32,768 material bytes,
including trailing air. Apply R49/R50's version and enum policy and validate custom-cell
metadata and every material ID in both modes.

Select standard if its encoded block payload is <=32,768 bytes; select raw otherwise. Codec
selection does not need a separate histogram pass or persistent per-chunk statistics. Encode
with bounded scratch storage, stopping the RLE attempt once committed output would exceed
the raw size. When omitting trailing air, defer a pending air run until a subsequent non-air
cell proves it is internal; omitted final air must not incorrectly trigger the raw fallback.
On fallback, use the original immutable block array for raw output. Metadata/framing/checksum
remain the same in either case; release snapshot ownership only after all required reads finish.

## Chunk Record Layout

The initial chunk-record checksum layout is confirmed: a 32-byte BLAKE3-256 footer inside
the length-framed chunk record, using the same record representation in base and WAL.
The exact hash input is `domain_prefix || world_uuid || record_bytes_before_checksum`.
Use `ZGW-CHUNK-1\0` including its trailing zero and the fixed 16-byte world UUID representation
from the validated container, never a textual UUID or native struct representation. Include
all record lengths; exclude the checksum itself. The record layout is:

| Field, in order | Encoding |
|---|---|
| Total record size, including checksum | u32 |
| Chunk ID | u32 |
| Persistent chunk revision | u64 |
| Persistent flags | u8 |
| Block codec | u8 |
| Block payload length | u32 |
| Block payload | Declared number of bytes |
| Metadata payload length | u32 |
| Metadata sections | Declared number of bytes |
| Chunk checksum | 32-byte BLAKE3-256 |

Fixed overhead is exactly 58 bytes, with no padding. Persistent flag bit 0 stores historical
`is_unreachable`; remaining bits are reserved and initially zero. Base and WAL use identical
records. Index entries remain `(u32 ChunkId, u64 offset)`, exactly 12 bytes, and are not part
of the chunk hash input. The container supplies world identity; offsets and segment/snapshot
identities are excluded so compatible records can retain their checksum when copied.
Source checksum verification remains required during copying.

A footer permits streaming without backpatching the checksum. Preserve this algorithm and
layout as part of the format-version contract, not a runtime setting. Hash-cost measurements and
alternative algorithms are follow-up improvements, not prerequisites for this initial choice.

## Binary Container Layouts

The initial save-format version was 1; version 2 added inventory schema 1 below.
Version 3 added the world's private blueprint library and unfinished-instance progress.
Version 4 added unfinished
world-work keys with each base and WAL snapshot. Version 5 gated platform-only direct stone
support and portable blueprint certification. Version 6 excluded loose-soil support and
placement-triggered compaction. Version 7 changes blueprint progress and transformation-marker
semantics. Version 8 adds the warehouse-state section to base, WAL and snapshot-zero hash
inputs while keeping the 120-byte base/WAL headers and 84-byte transaction header.
Version 9 adds the extraction-zone section to the same containers and hash inputs with
the same fixed header sizes. Version 10 requires fully admitted quarries and removes their
obsolete resource-mask byte. Version 11 replaces the complete zone image in each changed
WAL transaction with appended permanent bounds and changed zone-chunk images. Canonical
base zone snapshots kept the format-10 `ZGEXTR02` representation until format 14. Version 12 saves
the common world clock in global schema 2. Version 13 replaces `ZGWARE01` with
`ZGWARE02`, including typed quarry sources and persistent phase schedules. Version 14
replaces `ZGEXTR02` with `ZGEXTR03` and `ZGEXDL01` with `ZGEXDL02`, adding quarry
modes and their metadata revisions to base records and incremental updates.
Version 15 replaces `ZGWARE02` with `ZGWARE03`: only active delivery records remain,
the completed frontier becomes a cumulative retired count, and the completion byte is removed.
Version 16 introduces task kind 2 in `ZGWARE04` for warehouse-to-construction work.
Version 17 appends each warehouse's role in `ZGWARE05`.
Version 18 adds timed warehouse hauls and per-source dispatch cooldowns in `ZGWARE06`.
Version 19 adds durable normal-pair directions in `ZGWARE07`.
Version 20 adds toolbox material 24 and inventory schema 2 with item revisions and accepted hand-crafting schedules.
Version 21 adds cement material 25 and plain concrete material 26, and gives toolbox its own
quarry-cell code 27. Record widths and the inventory schema are unchanged.
Version 22 adds two delivery kinds for timed workbench freight in `ZGWARE08`.
Version 23 adds basket material 27, food crate material 28, inventory schema 3 and
chunk metadata section 4. Version 24 adds global schema 6 for gatherer registrations.
Version 25 adds sparse food warehouse balances in `ZGWARE09`. Version 26 uses
`ZGWARE10` for current local food tariffs. Version 27 uses `ZGWARE11` for food
shipments and active food balancing pairs. Version 28 adds direct workbench
inputs in `ZGWARE12`. Version 29 adds workbench-sourced construction in
`ZGWARE13`. The delivery record widths are shared with format 27. Format 30
adds the mandatory tree section in each chunk and global schema 7 for log piles,
growth schedules, and tree cutting orders.
It requires generator ID 2, version 2. The base and every WAL segment must pass
the version gate before they can supply gameplay data. Fixed base/WAL header
sizes remain unchanged. Compatible warehouse component schemas such as
`ZGWARE04` and `ZGWARE05` remain readable within format 30.
All integer fields are explicitly sized and little-endian; f32/f64 use
their IEEE-754 little-endian bit representation. Serialize fields individually without
native struct padding. UUIDs are fixed 16-byte sequences carried unchanged between records
and hash inputs, not text or platform-native UUID structs. Header sizes must match the
supported version's layout; a length alone does not authorize unknown fields or schemas.

### Base file

The physical order is:

```text
Base header
World descriptor
Global state
Chunk index
Player records
Blueprint-state byte length (u64), followed by blueprint checkpoint bytes
Pending-work byte length (u64), followed by canonical pending-work keys
Warehouse-state byte length (u64), followed by canonical warehouse/delivery snapshot bytes
Extraction-zone byte length (u64), followed by canonical zone snapshot bytes (`ZGEXTR03`)
Chunk records
Base physical checksum (32 bytes)
```

| Header field, in order | Encoding |
| --- | --- |
| Magic: `ZGWORLD\0` | 8 bytes |
| Save-format version | u32 |
| Header size | u32, initially 120 |
| Total file size, including checksum | u64 |
| World UUID | 16 bytes |
| Incorporated snapshot sequence | u64 |
| Incorporated snapshot digest | 32 bytes |
| World descriptor byte length | u32 |
| Global-state byte length | u32 |
| Chunk count | u64 |
| Player count | u64 |
| Player-record section byte length | u64 |
| Chunk-record section byte length | u64 |

The header is exactly 120 bytes. Section positions follow from these lengths and the
`chunk_count * 12` index length, using checked arithmetic; no separate section directory
is stored. The total must equal the actual file size, including the final 32-byte checksum.
Sections and records must consume their extents exactly, without overlaps, gaps, or trailing
unaccounted bytes. The index and base chunk records are sorted by chunk ID with no duplicates;
each index identity and absolute offset must select the matching complete chunk record.
Player records are sorted by player ID with no duplicates.
The blueprint, pending-work, warehouse-state and extraction-zone length prefixes are present
even when zero. Their bytes are outside the player-record and chunk-record
section lengths. Chunk-index absolute offsets account for all four sections.
Their declared lengths are bounded before allocation
and must fit the base's exact total extent.

Compaction writes a seekable temporary file: reserve the index, stream records, and finalize
index offsets and header lengths before computing the base physical checksum. Initially use
a final bounded streaming read of finalized bytes for that checksum. This adds a read but
avoids retaining the whole base in memory. Source verification under R45 remains required;
hashing the output does not replace it. Validate/synchronize the finished candidate before
installation, and preserve the incorporated logical snapshot digest independently of this
new physical checksum.

### Immutable world descriptor

| Field, in order | Encoding |
| --- | --- |
| Descriptor schema version | u16, initially 1 |
| Coordinate/chunk-ID layout version | u16, initially 1 |
| Chunk edge length | u16, initially 32 |
| World dimensions in chunks, X/Y/Z | [3]u32 |
| Topology flags | u8; bit 0 = wrap X, other bits initially zero |
| Generator ID | u16; 2 current natural/flat profile generator |
| Generator implementation version | u32, 2 |
| Seed | u64 |
| Generator-settings byte length | u32 |
| Generator settings | Declared bytes |
| Logical ticks per second | u32, initially 60 |

The descriptor occupies 41 bytes plus settings. Layout version 1 defines the existing
centered coordinate convention and chunk-ID packing; reconstruct derived masks/shifts from
validated dimensions rather than serializing them. Reject unsupported layout, chunk size,
topology, tick rate, generator identity/version, or settings. In particular, a saved topology
must match what the running engine supports. Settings are immutable for the world's lifetime.
Do not substitute runtime defaults for saved values. Incompatible generator behavior changes
advance the generator implementation identity/version and the world-save write/minimum-readable
versions so unsupported older worlds are rejected under Q1. Keep one current generator logic
with its supported settings profiles rather than historical implementations or required migration.

Generator ID 2, implementation version 2, is the only accepted generator. Settings start
with a profile byte: 0 natural, 1 flat. Flat settings are exactly one byte `{1}`. Natural
settings are exactly nine bytes, in this order:

| Field | Encoding |
| --- | --- |
| profile | u8 = 0 |
| beaches | u8 boolean, 0 or 1 |
| climate_displacement | u16 |
| island_count | u8 |
| large_deposits_per_resource | u8 |
| small_deposits_per_resource | u8 |
| feature_index_capacity | u16 |

Validate all settings against the current generator's parameter and layout rules. The
descriptor occupies 42 bytes for flat and 50 bytes for natural; its fixed part remains
41 bytes. Saved settings determine generation for absent chunks throughout the world's
lifetime.

### Global and player records

Global schema 2 contains `u16 schema_version = 2`, `u64 world_time_ms`, and
`u32 sub_ms_ns`, exactly 14 bytes. Require `sub_ms_ns < 1,000,000`; it retains input
conversion progress below a millisecond. Resume this exact time without adding offline
time or a process-local sample. Derive the terrain tick as
`floor((world_time_ms * 1,000,000 + sub_ms_ns) * ticks_per_second / 1,000,000,000)`
using widened integer arithmetic. The immutable descriptor still specifies 60 terrain
ticks per second, and stored terrain/construction/zone deadlines retain those units.
Global schema 3 keeps the clock fields and appends the workbench snapshot. It starts
with the four ASCII bytes `WB01` followed by `u64 max_id`. The remaining bytes are
zero or more 22-byte records sorted by ascending nonzero ID, each with `u64 id`,
three `u32` storage coordinates for the middle plank, `u8 front` and `u8 phase`.
The front values are North, East, South and West in order from zero. The phase
values are enabled, stopped, dismantled and deferred in order from zero. Dismantled
patterns stay ordinary terrain until an edit breaks the pattern. Deferred patterns
await construction handback. The maximum ID survives even when the last record
is removed. It must be nonzero and at least as large as every record ID. Readers
check world bounds and limit the snapshot to 262,144 records. Schema 3 records
restore with empty buffers, no selected recipe or accepted batch, and no outbound
cooldown.

Global schema 4 keeps the clock and uses workbench marker `WB02`, followed by
`u64 max_id` and `u32 record_count`. Each record begins with the 22-byte schema 3
registration, followed by a `u8` payload kind. Kind 0 ends the record. Kinds 1 and
2 append the production fields below, with kind 2 also appending the accepted
batch fields. Default production state uses kind 0, including for dismantled and
deferred patterns. The count and payload tags determine exact record lengths.

| Production field, in order | Encoding |
| --- | --- |
| Selected recipe | u8 |
| Present input, output, inbound reservations | Three buffers of four material bytes each |
| Accepted outbound count | u32 |
| Earliest next outbound departure | u64 milliseconds, u32 sub-millisecond nanoseconds |

| Accepted batch field, in order | Encoding |
| --- | --- |
| Accepted recipe | u8 |
| Worker and status | u8, bit 0 is 0 for player or 1 for NPC, bit 1 marks waiting for output, other bits zero |
| Accepted at, assigned start, deadline | Three timestamps, each u64 milliseconds and u32 sub-millisecond nanoseconds |
| Accepted products | Four material bytes |

Recipe IDs from zero are planks, toolbox from a log, cement, plain concrete, pallets,
basket, toolbox from planks and sapling. Sapling uses ID 7. Buffers
store one byte per material unit in buffer order, followed by zeros for unused
slots. Repeated units and mixed output retain their order. Readers check the
record limit, exact payload consumption, valid recipe and materials, projected
input capacity and batch consistency. Inbound reservations and the accepted
outbound count must agree with the active workbench deliveries at the saved clock.
The batch deadline and frozen products
must match its accepted recipe and worker. For an NPC batch consuming one unit of
one ingredient, the assigned start can precede acceptance by up to five seconds
or half the NPC duration, whichever is smaller. Other assigned starts equal
acceptance. Acceptance cannot follow the saved clock. A waiting batch must have
reached its deadline and still need output space. A running batch may be due at
the capture time. The next departure cannot be more than one world second beyond
that time.

Global schema 5 uses workbench marker `WB03` and retains the schema 4 fields.
Kinds 3 and 4 extend kind 1 with one timestamp encoded as `u64 milliseconds`
and `u32 sub-millisecond nanoseconds`. Kind 3 records when an enabled, idle
bench without present input last became eligible for arrival-based timing.
Kind 4 records the scheduled handover time of the delivered unit that made an
enabled, idle bench ready for NPC admission. Both kinds require a single-input,
single-unit recipe. The timestamp cannot follow the saved clock. Kind 4 requires
one present input, empty inbound reservations and whole milliseconds. Readers still accept schema 4 and
rebuild its eligibility boundary at the saved clock.

Schemas 4 and 5 use at most 94 bytes per workbench. Two maximum-size global copies
and the ID sort scratch fit within 50 MiB at the 262,144-record limit.

The global record shares the same transaction and compaction boundary as all world and
player records. Schema 2 remains readable and represents an empty workbench state.
Clock-only WAL updates retain the prior workbench bytes and their schema when present.
Schema 1 is incompatible with format 12. [Runtime clock policy](../../docs/world-clock.md).

Global schema 6 keeps the 14-byte clock header, followed by the workbench image
size (u32), next gatherer identity (u64), record count (u32), the workbench image
and the gatherer records. The clock-only schema has no gatherer records. Each
68-byte gatherer record stores, in order, codec version 1 (u8), enabled (u8),
registration ID (u64), basket cell ([3]u32), units (u16), anchor time (u64
milliseconds and u32 sub-millisecond nanoseconds), cycle basis (u64 seconds),
progress and rounding count (low 96 bits and high 32 bits of a u128), and progress
basis (u64 seconds). The completed fraction is progress divided by the progress
basis in nanoseconds. Rebuild climate overlap and harvest deadlines at restore.
[Gatherer codec](../../src/voxel_app/persistence/gatherers.zig)

Global schema 7 keeps the schema 6 prefix and appends ordered sections, each with
a kind (u8), version (u16), byte length (u32) and payload. The log pile section uses
kind 1, version 1. Its payload is the next pile ID (u64), record count (u32),
and 31 bytes per pile. Each row contains the lifetime (u64), canonical root
([3]u32), neighbor (u8, west/east/south/north = 0/1/2/3 or 255 for absent), initial
root height (u8), remaining stock (u8), and next dispatch time (u64 milliseconds).
Rows use increasing lifetime IDs below the next ID. Retain the next ID after the
last pile is emptied. Clock-only commits retain this section when present.
[Log pile codec](../../src/voxel_app/persistence/log_piles.zig)

The tree growth section uses kind 2, version 1. Format-30 saves without this
section start with an empty growth schedule and next planted lifetime 1.
The payload begins with the tree catalog version (u16), next planted lifetime
(u64) and active record count (u32). Each record is 36 bytes.

| Field, in order | Encoding |
| --- | --- |
| Planted lifetime | u64 |
| Canonical root | [3]u32 |
| Current stage | u8, 0 sapling or 1 young |
| Adult shape ID | u8, catalog adult IDs |
| Quarter-turns shared by both stages and adult | u8, 0–3 |
| Waiting for a dependency | u8, 0 or 1 |
| Next transition deadline | u64 world milliseconds, u32 sub-millisecond nanoseconds |

Rows use increasing nonzero lifetimes below the next lifetime and unique roots.
Every planted chunk record must also have a lifetime below the next lifetime
in the same snapshot. The worker validates each scheduled stage against its saved root chunk. A
waiting row keeps its elapsed deadline and gets one eligibility check after
reopen to derive its current dependency. Keep the next planted lifetime even
after the last timer retires. Clock-only commits retain the growth section, and
WAL validation rejects a decreased next lifetime.
[Tree growth codec](../../src/voxel_app/persistence/tree_growth.zig)

The tree cutting order section uses kind 3, version 1. A format-30 save without
this section starts with no orders and next order ID 1. The payload starts with
the next order ID (u64), order count (u32) and total target count (u32). Orders
appear in increasing ID order below the next ID. Each order has this header
followed by its target rows.

| Order field, in order | Encoding |
| --- | --- |
| Order ID | u64, positive and below 2⁵² |
| Canonical minimum and inclusive sizes in blocks | [3]u32 each, X wraps |
| First selected XY corner | [2]u32 |
| Mode | u8, 0 enabled, 1 stopped, 2 canceled |
| Target count | u16, 1–4,096 |

| Target field, in order | Encoding |
| --- | --- |
| Tree lifetime | u64, zero for a generated tree |
| Canonical root | [3]u32 |
| Status | u8, 0 pending, 1 paid, 2 resolved |
| Paid start and deadline | u64 world milliseconds and u32 sub-millisecond nanoseconds each |

Targets retain their original sweep rank while an order remains. The key is
the XY diagonal offset from the first corner, then the Y offset, root Z and
lifetime. Pending and resolved rows store zero timestamps. A paid deadline is
30 world seconds after the paid start and can be overdue when captured. Each
pending or paid target retains one exclusive claim to its adult root. Retain
paid work when stopped or canceled. Cancellation resolves the pending targets
immediately. Omit orders once every row resolves. The worker checks retained
claims against adult roots in the saved chunk images or the generator. On
reopen, derive the save capacity reserved for the future piles from the paid
rows. When every remaining cut is paid, the final cut uses the space from its
retired order.

Retain the next order ID after the last order retires. Clock-only commits
retain the section. WAL validation rejects a decreased next ID, reuse of a
retired ID, changes to an existing order's selection or target identities, and
changes to the start or deadline of a cut that remains paid. A later commit can
resolve a paid cut or omit its order only once that cut's deadline has elapsed.
Newly paid rows must start at or after the previous committed world time.
Their start times cannot exceed the worker limit even if prior cuts finished
at their earliest legal deadlines. A slot freed at a deadline can start new
work at that same time.
[Tree cutting order codec](../../src/voxel_app/persistence/tree_cut_orders.zig)

Each player record has this layout:

| Field, in order | Encoding |
| --- | --- |
| Total player-record size, including its size field | u32 |
| Player schema version | u16, initially 1 |
| Player ID | u64 |
| Feet position, X/Y/Z | [3]f64 |
| Yaw and pitch, radians | [2]f32 |
| Inventory schema version | u16 |
| Inventory payload length | u32 |
| Inventory payload | Declared bytes |

Legacy inventory schema 0 has a zero payload length and occupies 52 bytes in total;
reading it initializes an empty slot. Legacy schema 1 has a one-byte material payload
and occupies 53 bytes; both legacy forms restore inventory revision zero, craft generation
zero and no accepted craft. Format 20 retains schema 1 for players with zero inventory revision, zero craft generation
and no schedule; it writes schema 2 once either has a generation. This preserves tight
supported player-byte limits for unchanged legacy worlds. Schema 2 has a 50-byte payload
and 102-byte total record. Its fields are:

| Field, in order | Encoding |
| --- | --- |
| Carried material, 0 for empty | u8 |
| Inventory revision | u64 |
| Latest accepted craft generation | u64 |
| Recipe | u8, 0 none, 1 planks, 2 toolbox from a log, 3 pallet, 4 basket, 5 toolbox from planks, 6 sapling |
| Craft input revision | u64 |
| Craft accepted start milliseconds and nanosecond remainder | u64, u32 |
| Craft deadline milliseconds and nanosecond remainder | u64, u32 |

All fields are little endian. Without an active craft, input revision and both times
must be zero; the latest accepted generation remains. An active craft requires its
recipe's material (log 9 or planks 10), a nonzero latest generation, matching
input/inventory revisions, canonical clock remainders, and a deadline exactly one
recipe duration after the accepted start with the same remainder. Checked addition
rejects overflow. The active craft's
generation is the latest accepted generation. Completion and successful spending clear
its schedule and advance the item revision in the same authoritative inventory change.
Cancellation clears the schedule while retaining the item and its revision.

Inventory schema 3 appends the 12-byte crate item to schema 2, with a 62-byte
payload and 114-byte total record. Its fields are codec version 1 (u16), units
from 1–1,000 (u16) and the last settled 30-second food tick (u64) at or before
capture. Only a player holding a food crate has this payload.

Carried IDs are 2, 4, 5, 6, 8–14, 16–19, and 23–28. Reject other values,
unsupported inventory schemas, incorrect payload lengths, invalid schedules, and nonfinite
coordinates/angles. Player schema remains 1. Read each player using its declared record
length, then validate exactly the declared player count in ascending ID order.

Restore feet position/view under R17's motion-reset and authoritative collision-validation
rules, and restore the inventory slot for that player ID. Partial holds and optimistic
predictions have no persistent representation. Accepted terrain/inventory transfers are
captured together; rejected edits cannot alter the saved slot. The record has no individual
checksum: its container's physical checksum or transaction digest covers it.

Persist all known players, including offline players, sorted by unique player ID. A
simultaneous-player target does not limit historical records. Each WAL transaction
contains complete global state, the complete player array, and the complete pending-work
set, plus only changed chunks and ordered blueprint operations. Warehouse
state is replaced when changed; zone records append, existing quarry modes update,
and occupied chunks are replaced individually. A transaction retains each unchanged domain or zone chunk.
Player eligibility still follows R42; client/session command dependency watermarks are
resolved before capture and are not serialized as persistent session counters. Validate
record counts and exact section consumption before publishing recovered state.

### WAL segment and transaction framing

Each segment begins with this immutable header:

| Field, in order | Encoding |
| --- | --- |
| Magic: `ZGWAL\0\0\0` | 8 bytes |
| Save-format version | u32 |
| Header size | u32, initially 120 |
| World UUID | 16 bytes |
| Segment UUID | 16 bytes |
| Predecessor snapshot sequence | u64 |
| Predecessor snapshot digest | 32 bytes |
| Header checksum | 32 bytes |

The header is exactly 120 bytes. Generate a new unique segment UUID at rotation. There is
no mutable total-WAL-size field. The predecessor is the committed snapshot immediately
before this segment; its first transaction must name that predecessor, and each subsequent
transaction must name the preceding commit. Recovery follows validated links rather than
filenames, modification times, or numerical adjacency of attempted snapshot sequences.
Verify the header checksum even when no transactions follow. Establish and synchronize the
header and directory entry under the existing creation/rotation durability contract.

Each transaction consists of header, complete global state, complete player array,
blueprint-operation byte length (u64), blueprint operations, pending-work byte length
(u64), canonical pending-work keys, warehouse-state prefix (u64), optional warehouse snapshot,
extraction-zone prefix (u64), optional incremental extraction-zone changes, changed chunk
records, and commit footer. For both optional domains, `0xffffffffffffffff` retains the prior
state and has no payload. A warehouse length of zero clears its image. Other warehouse
lengths delimit a replacement image. A zone length delimits a nonempty `ZGEXDL02` update;
zero is invalid and cannot clear permanent claims. The transaction header is
exactly 84 bytes:

| Field, in order | Encoding |
| --- | --- |
| Begin marker: `ZGTXBEG1` | 8 bytes |
| Snapshot sequence | u64 |
| Previous committed sequence | u64 |
| Previous committed digest | 32 bytes |
| Global-state byte length | u32 |
| Player count | u64 |
| Player-record section byte length | u64 |
| Changed-chunk count | u64 |

The commit footer is exactly 56 bytes:

| Field, in order | Encoding |
| --- | --- |
| Commit marker: `ZGTXEND1` | 8 bytes |
| Total transaction size, including header and footer | u64 |
| Snapshot sequence, repeated | u64 |
| Transaction digest | 32 bytes |

The changed-chunk count is known at capture, while compressed sizes become known during
encoding. Put the total transaction size only in the footer, allowing streaming without
WAL backpatching or retaining all encoded chunks. Release snapshot references under R29.
Parse the declared global, player, blueprint, pending-work, warehouse and extraction-zone
sections and exactly the declared number of length-framed
chunk records before expecting a footer; never search payload bytes for magic markers.
Reject duplicate chunk IDs within a transaction. Chunk records use the identical base/WAL
representation already defined; WAL chunk ordering need not match the sorted base order.

The footer's size must equal bytes consumed from the transaction start through its digest,
and its repeated sequence must match the header. Validate all framing, predecessor links,
checksums, and payload semantics before accepting a recoverable snapshot. A marker alone
does not establish a commit. Writer success still requires synchronization before
acknowledgment; partial writes and failure repair remain governed by R23/R30/R55.

### Unfinished world-work keys

`deferred_world_work.zig` defines a finite typed reconciliation obligation. The enclosing
base/WAL section starts with its byte length as u64, followed by zero or more five-byte
records without a per-record header or native padding:

| Field, in order | Encoding |
| --- | --- |
| Work kind | u8; 1 = road-shape reconciliation, all other values unsupported |
| Chunk ID | u32 |

Sort strictly by numeric kind, then numeric chunk ID; duplicates and out-of-order keys
are invalid. Require the byte length to be divisible by five, at most 4,096 entries
(20,480 payload bytes), and every chunk ID to lie within the saved world's dimensions.
Bound section bytes before reading/allocating them; validate the complete set before
allocating runtime keys or publishing state. A zero-byte payload denotes an empty set.
Every committed snapshot replaces the complete prior set, including when empty;
this section is not an operation journal.

Marking an obligation accompanies accepted world effects in the same snapshot. Clearing
an obligation accompanies its completed current-world result. A snapshot may retain a key
alongside already committed partial reconciliation effects; restart repeats the whole pass.
Road shape and ownership remain ordinary chunk metadata. Runtime cursors, revision
observations, repeat flags, and dependency waits are not serialized. Restore scheduling
directly from saved keys before readiness and load dependencies on demand. Existing
source ownership and selected-command-prefix rules still apply; a nonempty work set does
not itself block any save kind. Future work kinds require explicit shared schemas/handlers
and the enclosing world-version compatibility policy.

The capture owns an immutable encoded set; storage owns the last committed encoded set.
Base compaction copies its frozen set and preserves any newer live committed membership.
See [persisted unfinished world work](../features/deferred-world-work.md).

### Warehouse registrations and accepted cargo

`persistence/warehouses.zig` defines one complete compact snapshot. A zero-byte image is the
empty initial state. A current nonempty image starts with this exact 53-byte header
(older readable images retain their 48-byte header):

| Field, in order | Encoding |
| --- | --- |
| Magic `ZGWARE13` with workbench builders, otherwise `ZGWARE12` with direct workbench input cargo, `ZGWARE11` with food hauls or food pair directions, or `ZGWARE10` (`ZGWARE04`–`ZGWARE09` also readable) | 8 bytes |
| Next warehouse ID | u64 |
| Warehouse domain generation | u64 |
| Next delivery ID | u64 |
| Cumulative retired-delivery count | u64 |
| Warehouse record count | u32 |
| Active delivery record count | u32 |
| Pair encoding (`ZGWARE07`–`ZGWARE13`), sparse = 0, dense = 1 | u8 |
| Active normal-pair count (`ZGWARE07`–`ZGWARE13`) | u32 |

Warehouse records follow in strictly increasing ID order. The fixed part has
60 bytes, 52 bytes in `ZGWARE05`, or 51 bytes in `ZGWARE04`:

| Field, in order | Encoding |
| --- | --- |
| Warehouse ID and lifetime | [2]u64 |
| Fixed origin, X/Y/Z in canonical block coordinates | [3]u32 |
| Relative footprint bounds, xmin/xmax/ymin/ymax | [4]i8 |
| Configured cargo material | u8 |
| Stock and aggregate incoming promise | [2]u16 |
| Active column count | u8 |
| Enabled | u8 boolean, 0 or 1 |
| Accepted task obligation count | u32 |
| Record revision | u64 |
| Role (`ZGWARE05`–`ZGWARE13`), Normal = 0, Requesting = 1, Providing = 2 | u8 |
| Earliest next warehouse dispatch in simulation milliseconds (`ZGWARE06`–`ZGWARE13`) | u64 |

Unknown role values are rejected. A `ZGWARE04` record has the Normal role. Role
edits preserve material, enabled state, stock, incoming promises, refund places and
accepted obligations; quarry and construction admissions are independent of role.
Cooldown is zero or at least 1,000 ms; a smaller nonzero value cannot follow a
valid departure. Both older warehouse encodings restore zero dispatch cooldown. An accepted legacy
kind-0 transfer remains an unscheduled transfer; restore does not start its timer.

In `ZGWARE09`–`ZGWARE13`, a food warehouse (material 28) appends 18 bytes and
sets both u16 stock and promise fields to zero. The extension stores codec
version 1 (u16), food stock (u32), last settled 30-second food tick (u64) and
edible incoming units (u32). Stock plus promises must fit physical capacity.

Active delivery records follow in strictly increasing ID order, each exactly 122 bytes:

| Field, in order | Encoding |
| --- | --- |
| Delivery ID | u64 |
| Delivery kind (unscheduled warehouse transfer = 0, quarry to warehouse = 1, warehouse to construction = 2, timed warehouse haul = 3, warehouse to workbench = 4, workbench to warehouse = 5, warehouse food haul = 6, gatherer food haul = 7, workbench to workbench = 8, workbench to construction = 9) | u8 |
| Source ID and lifetime | [2]u64 |
| Destination ID and lifetime | [2]u64 |
| Cargo material | u8 |
| Accepted quantity, owned cargo, remaining destination promise | [3]u16 |
| Schedule for the delivery kind (all zeroes for kind 0) | 74 bytes |

A quarry schedule stores source material (`u8`), source cell and destination endpoint
(each `[3]u32`), actual start, assigned start, extraction deadline, arrival deadline,
fixed haul duration and travel food cost (each `u64`, milliseconds for times), and
phase (`u8`: extracting = 0, hauling = 1). Quarry quantity is exactly one. The
source ID/lifetime identify its permanent quarry; no source warehouse is required.
Current ordinary starts have equal assigned and actual timestamps. Durations must
match the source material, and arrival equals extraction deadline plus haul duration.
The cost is the paid haul tariff plus 30 for extraction in `ZGWARE10`–`ZGWARE13`.
Earlier images store the old travel annotation. Verify it against
the historical tariff before deriving the current cost on restore. Preserve
the accepted job and do not replay its payment.

A construction schedule stores the following fields in order:

| Bytes in the 74-byte payload | Value |
| --- | --- |
| 0–11 | Blueprint target X, Y, Z (three u32) |
| 12–15 | Definition cell index (u32) |
| 16–27 | Source pickup X, Y, Z (three u32) |
| 28–59 | Dispatch, arrival and installation deadline in milliseconds, then food cost (four u64) |
| 60–73 | Fourteen zero bytes |

The cost in `ZGWARE10`–`ZGWARE13` includes 20 for installation and the haul
tariff. Older travel annotations are verified and converted on restore. The installation
deadline is 3,000 simulation milliseconds after arrival. Both construction kinds restore
the cell claim and one occupied builder slot. A warehouse builder holds one physical
refund place at the original warehouse if present. A workbench builder in `ZGWARE13`
uses its source's base-level output handover cell and holds an outbound obligation when
the original workbench exists. Its cancellation can return cargo using a free output slot
at the definitive decision. Either construction kind can install supported cargo after
the original source disappears. [Construction recovery rules](../features/direct-workbench-deliveries.md#ownership-and-recovery)

A timed warehouse haul (`ZGWARE06`–`ZGWARE13`) stores pickup X/Y/Z and dropoff X/Y/Z
(six `u32`, bytes 0–23), dispatch time, arrival time and fixed travel food cost
(three `u64`, bytes 24–47), then 26 zero bytes. Quantity is exactly one. Both
endpoints must identify existing warehouses with the cargo material. Coordinates,
directional travel cost, arrival arithmetic, static center range and the canonical
minimum-time endpoint pair are validated. The source's next dispatch time must be
at least dispatch plus 1,000 ms, with checked arithmetic. Subtracting 1,000 ms
from that cooldown identifies the latest accepted departure, which must equal a
live job's dispatch or be at least 1,000 ms later, including when the latest job
has retired. Live dispatches from the same source must be at least 1,000 ms apart. Mutable roles and Stop
do not invalidate already accepted work. Restore rebuilds one arrival deadline
per live haul, preserving its original dispatch, arrival and paid food. Handover
retires the task and leaves the source cooldown durable even when no task remains.

Workbench freight uses the same 74-byte schedule layout in `ZGWARE08`–`ZGWARE13`. Each trip
owns one unit of cargo and one destination promise. Kind 4 reserves an ingredient
at the workbench and owns a source warehouse obligation. Kind 5 owns a workbench
outbound obligation and reserves one place at the destination warehouse. The workbench
endpoint uses the registration ID for both its ID and lifetime. Recovery checks the
accepted times, cost, and canonical handover cells against both saved registrations,
including the workbench center range. Live outbound dispatches from the same workbench
must be at least 1,000 ms apart, consistent with its saved next-departure time.
Kind 8 (`ZGWARE12`–`ZGWARE13`) binds both workbench registrations and combines a
source outbound obligation with a receiving ingredient promise. Restore validates
its two aisle handover cells, wrapped middle-plank reach, time and tariff. All
outbound trips use one shared sender cooldown, including construction in kind 9.
Stopped endpoints retain accepted cargo and promises. Each restored trip retains
its original arrival deadline and consumes the matching promise once on handover.

Food haul kinds 6 and 7 use the first 48 bytes of the timed schedule in
`ZGWARE11`–`ZGWARE13`. The following 11 bytes hold intended units (u16), external payment
(u32), receiver payment included in that external payment (u32) and the
acceptance threshold (u8, majority = 0, one-third = 1). The remaining 15 bytes
are zero. The accepted quantity is one crate. The owned cargo and remaining promise
fields count departing and edible arrival units respectively. Recovery recomputes
them from the intended load, payment and transit ticks. A gatherer source must
match the saved registration. Recovery validates payment, eligibility at the
saved acceptance threshold and the edible promise. [Warehouse codec](../../src/voxel_app/persistence/warehouses.zig)

Normal-pair directions follow the delivery records. Each reference is a zero-based
ordinal into this image's sorted warehouse table, so it binds the complete current ID
and lifetime without repeating either. Ordinals must identify two distinct current
registrations, with the lower ordinal first. Sparse records are sorted `u32` values:
first ordinal in bits 13–24, second in bits 1–12, direction in bit 0 (0 = first to
second, 1 = second to first); bits 25–31 are zero. Duplicate pairs, including opposite
directions, are rejected.

For `N` warehouses there are `M=N*(N-1)/2` unordered pairs. Dense encoding uses
`ceil(M/4)` bytes, with two low-to-high bits per pair in lexicographic ordinal order:
0 = idle, 1 = first to second, 2 = second to first, 3 = invalid. Unused high bits in
the last byte are zero. The nonzero count must match the header. Dense encoding is
required exactly when it is smaller than `4*active_pair_count`; ties use sparse.
Ordinary sparse saves allocate and sort only their actual active pairs.

Only eligible same-material enabled Normal registrations with positive active
columns may retain a direction. Recovery validates the strict five-point stop gap
using stock plus incoming and validates the full eligible-relay neighbor rule with
a bounded three-axis index. A direction survives after its last cargo arrives,
including a gap above five and at most ten points. Missing pairs and all older
images mean idle. Runtime configuration generations are rebound on restore;
role, Stop, material, active-column and relevant topology edits clear affected
history before a later save. A pair cannot attach to another registration lifetime.
All image pairs are validated before recovery allocates durable pair rows.

Nonempty image length is exactly `53 + 60*N + 18*food_warehouse_count + 122*delivery_count + pair_bytes`
for `ZGWARE09`–`ZGWARE13`, with no food warehouse rows in `ZGWARE07` and `ZGWARE08`.
It is `48 + 60*N + 122*delivery_count` for `ZGWARE06`,
`48 + 52*N + 122*delivery_count` for `ZGWARE05`, or
`48 + 51*N + 122*delivery_count` for `ZGWARE04`.
The current limits are 4,096 warehouses, 131,072 simultaneously active tasks worldwide
and 18 MiB image bytes. The full task-cap image without pairs is 16,236,597 bytes.
Conservatively modeling every one of the 8,386,560 unordered pairs adds 2,096,640
bytes, for 18,333,237 bytes before food rows. The 18-byte extensions can add
up to 73,728 bytes, leaving at least 467,403 bytes of headroom under the 18 MiB
image limit. Actual pair counts depend on geometry and the fill gap.
The save working limit is 64 MiB. Runtime pair rows are separately bounded
by participating registrations, not pair count: at most 4 MiB of direction bits
plus the bounded identity-slot table and endpoint metadata. Counts, multiplication,
mode, exact byte length and bounds are checked before allocation. Cargo materials are IDs 2, 5, 6, 8–14, 16–19, and 23–28. The image has no separate checksum:
its enclosing base physical checksum, initial anchor or WAL digest covers all its bytes.

IDs/lifetimes are nonzero; warehouse endpoint IDs lie below the next warehouse ID.
Warehouse registration lifetimes are independent of their numeric IDs; task
endpoints must match each registration's exact ID and lifetime.
A quarry source has its permanent zone ID as its lifetime. World-session identities
and endpoint kinds are reconstructed for the newly opened session. Geometry must form a
legal at-most-5-by-5 footprint with valid full six-level bounds.
Stock, incoming promises and physical places held for construction refunds must fit
the physical capacity. Active columns cannot exceed the footprint. Disabling columns
preserves promises already made.

Task IDs are unique, nonzero and below the monotonic next delivery ID; gaps identify
retired tasks. Require `next_id - 1 = active_record_count + retired_count`, with
`retired_count < next_id`, using checked bounds before subtraction. This catches a
missing active record or inconsistent issuance/retirement count without walking any ID gap.
Active tasks retain their full accepted quantity as cargo. Deliveries to warehouses
also retain an equal destination promise. Construction deliveries have zero destination
promise and claim a single blueprint target. A construction job can outlive its source
registration. Every matching warehouse registration must carry the task's material.
Aggregate validation reproduces each warehouse's incoming and obligation counts.
Quarry custody additionally validates
its permanent source claim, removed physical cell, unique source, current layer,
phase/time relationship, extraction limit, original supply range, chosen side endpoint
and fixed travel cost. Restore does not rerank the accepted warehouse against later
demand or lifecycle changes.
Rebuild per-quarry extracting/obligation counts and the deadline heap from unfinished
jobs; never serialize those derived structures or discover active jobs by scanning terrain.
Successful handover credits stock, consumes the matching promise and obligations, removes
the active record and increments the retired count in one coherent transition. A completed
endpoint may then unregister without retaining its terminal task. Repeated handover or due
phase replay for any missing issued ID has no resource effect. Every old start returns
`RetiredDelivery` immediately, including matching intents that format 14 replayed while
an older active ID pinned their completed record. Live matching retries still replay;
live mismatched intents conflict; future IDs cannot be skipped. ID zero is invalid.
No tombstone collection grows with history, and restore allocation and work depend on
active records rather than the highest issued ID. Enclosing checksums and the coherent
snapshot transaction still protect all issuance, resource and terrain facts together.

Claims, layout permutations, rendered goods, subscriptions and external command ledgers are
not serialized. After decoding the canonical records, rebuild claims/layouts and validate the
member pallets, reserved envelope and support against the coherent terrain/construction state
before admitting commands. Warehouse domain generations advance only after successful
preflight; capture acknowledgment retires only its captured generation. The codec defines
accepted cargo custody and completion state, not a full logistics scheduler.

Store validates a borrowed warehouse image with streaming task reads, warehouse
aggregates and sorted warehouse claim references. A separate sorted array of
construction target keys detects duplicate reservations. The array has one entry
per accepted builder and is released before warehouse claim validation. Store does not build a disposable
copy of the live delivery ledger or deadline heap solely for capture, base/WAL
validation or compaction. Service restore builds those live structures once and
retains all checks against coherent terrain, zones and world time. Capture still
reserves both encoded byte images and the maximum scratch of its non-overlapping
validation/encoding phases under the shared working-memory budget.

### Extraction zones

`persistence/extraction_zones.zig` defines the complete base/initial zone image. A zero-byte
image is empty. A nonempty image has this exact 24-byte header:

| Field, in order | Encoding |
| --- | --- |
| Magic: `ZGEXTR03` | 8 bytes |
| Zone revision | u64, nonzero |
| Permanent zone count | u32, nonzero |
| Occupied-chunk count | u32 |

Permanent zone records follow in creation order; identity is the one-based position.
Each record is exactly 33 bytes:

| Field, in order | Encoding |
| --- | --- |
| Minimum canonical X/Y/Z | [3]u32 |
| Inclusive extents | [3]u32 |
| Mode revision | u64, nonzero |
| Enabled | u8: 0 = stopped, 1 = enabled; other values invalid |

New registrations start enabled at mode revision 1. Each actual mode change increments
that quarry's mode revision without wrapping; same-value requests leave it unchanged.
Bounds and identity are permanent. There is no resource mask or per-zone certification
field. Supported-format quarries are certified by the checked registration/mutation
history; the whole-world version gate excludes permissive records.

Only chunks with occupied zone cells follow. Chunks are sorted by Z, Y, then X. Each chunk
starts with canonical X/Y/Z chunk coordinates ([3]u32) and occupied cell count (u16), a
14-byte chunk header. Each cell has its local x-fast index (u16) and flags (u8), and entries
are sorted by local index. The low five flag bits store the material ID, with code 24
for custom material 255, code 27 for toolbox material 24 and code 29 for basket
material 27. Earlier toolbox writes used
the same code as unformed adaptive roads, so historical code 24 still decodes as a road.
Flag bit 5 records construction provenance. Flag bit 6
appends a formed-road descriptor with high endpoint ([3]u32), downhill direction (u8),
formation length (u32), and section index (u32). Flag bit 7 appends a pending grass deadline
(u64) for bare soil. The enclosing base checksum or initial anchor covers the entire image.

Current WAL transactions use a changed-zone section instead of the complete image:

| Field, in order | Encoding |
| --- | --- |
| Magic: `ZGEXDL02` | 8 bytes |
| Previous durable zone revision | u64 |
| Captured zone revision | u64 |
| Previous permanent record count | u32 |
| Appended permanent record count | u32 |
| Changed zone-chunk count | u32 |
| Changed existing mode count | u32 |
| New permanent records, in creation order | 33 bytes each, as above |
| Changed existing modes, sorted by zone ID | 17 bytes each, as below |
| Changed zone chunks, sorted by Z/Y/X | Complete chunk records, as above |

The fixed update header is 40 bytes. Each changed mode has the following exact layout:

| Field, in order | Encoding |
| --- | --- |
| Permanent zone ID | u64, nonzero and no greater than previous permanent record count |
| Captured mode revision | u64, nonzero and greater than that zone's applied mode revision |
| Enabled | u8: 0 = stopped, 1 = enabled; other values invalid |

The previous zone revision and record count must match the applied durable state; the
captured zone revision is nonzero and differs from its predecessor. The total permanent
record count must be nonzero and fit u32. New IDs continue at `previous_count + 1`.
An appended record already includes its captured mode, so it has no separate mode entry
in that update. Existing-mode entries must have strictly increasing IDs and their count
cannot exceed the previous permanent record count. Several toggles may coalesce into a
higher mode revision with the same final enabled value as the preceding durable cut.
Existing bounds/IDs are never replaced or removed.

Each changed chunk replaces its complete occupied image, with missing cells removed. A
zero cell count explicitly removes the old occupied chunk while retaining every permanent
claim. Unlisted chunks retain their previous image. An all-air registration can append its
33-byte record without rewriting occupied cells already in the same chunk. A mode-only
update costs `40 + 17 * changed_mode_count` bytes and neither reads nor replaces occupied
chunks. Duplicate or unsorted mode/chunk/cell identities, invalid mode fields, malformed
extents, unsupported cells, and unconsumed bytes are rejected.

The current full-image and update limits are independently 32 MiB. Header counts and
minimum wire extents are checked before count-sized allocation. Preparation validates
fields while building owned records and requires exact consumption before publishing them.
Capture reuses its size/memory preflight in the same authority turn; revision/count checks
reject stale plans without rescanning occupied cells. It freezes only dirty occupied chunks,
appended records and changed existing modes. Durable dirty sets and captured persistence
revisions are separate from the bounded client delta history. A failed capture/transaction
acknowledges nothing. Successful commit acknowledges its captured metadata prefix, matching
chunk persistence revisions, and matching mode revisions for both appended and changed
records. Later cell, timer, slope, registration or mode changes remain dirty, including a
toggle of a newly appended quarry after capture. Writer preparation owns only changed
encoded chunk buffers and small record/mode arrays, and reserves fallible table growth
before the footer; commit publishes the complete transaction without allocation. Base
creation, save-as, and compaction assemble the canonical full image.

Applied replay checks the complete footer/digest before its one field-validation/build pass.
Verification-only and already-applied history retain strict validation without native
preparation; a complete zone payload in an incomplete transaction still receives its
field/framing checks. The raw base zone image is freed after decode and snapshot-zero
hashing, before replay or compaction. Startup still compacts a full base and service
recovery validates the complete reserved terrain volume.

Recovery preserves enabled/stopped modes and rebuilds chunk claim references, support
indexes, layer occupancy/frontiers, and grass deadline queues. The zone bounds reserve
original and excavated air. Each occupied cell must have a supported quarry cargo outcome,
belong to exactly one zone, and have a corresponding hole in world-data. A claim cannot
intersect canonical immutable deeprock, even when exhausted. Warehouse floors cannot belong
to a quarry. Modes, occupied cells, terrain holes, player inventory, accepted job phases and
warehouse promises share one snapshot. A stopped quarry remains closed to new job
acceptance while its restored accepted jobs finish through handover. Derived frontier
counts and client publication history are not serialized.

The decoder validates schema and ownership/integrity fields; restore does not rerun every
structural admission proof or certify arbitrary handcrafted geometry. The certified-quarry
invariant introduced in format 10 comes from the sole checked authoritative registration
and mutation paths. Base and WAL version mismatches both return the ordinary
`UnsupportedFormat` error before world effects; opening an old save does not rewrite,
truncate, or delete its data. For a recognizable WAL header, verify the envelope, world
identity, and header digest before classifying its version. A damaged version byte with a
stale digest is `Corruption`, while a checksum-valid unsupported version is
`UnsupportedFormat`.

### Blueprint definitions and active instances

`persistence/blueprints.zig` implements these records. All fields are serialized in the
listed order without padding; the enclosing base checksum or WAL digest protects them.
There is no separate blueprint rules version. Names are canonical UTF-8 with outer Unicode
whitespace removed, 1–100 Unicode scalar values and at most 400 bytes; line breaks and
control characters are forbidden. Duplicate names are permitted. Definition IDs and
instance IDs occupy independent monotonically increasing nonzero u64 spaces. Exhaustion
rejects new allocations rather than wrapping or reusing an ID.

| Record | Fields in order |
| --- | --- |
| Immutable definition | ID u64, owner/player ID u64, name byte length u16, name bytes, compact size [3]u32, occupied target count u32, dense-cell byte length u32, dense logical material bytes |
| Instance identity/transform | ID u64, definition ID u64, owner/player ID u64, normalized world origin [3]u32, clockwise quarter-turn u8 (0–3) |

Definition cells use x-fast order `index = (z * size_y + y) * size_x + x`. The byte
length must equal the checked volume. Both horizontal cell counts must be no greater than
`min(world_blocks_x / 2 - 1, world_blocks_y)`; every dimension is positive and all six
outer faces contain at least one occupied cell. Accepted logical materials are air 0,
dirt 2, sand 5, crushed stone 8, tree trunk 9, planks 10, rebar 11, reinforced concrete 12,
solid country road 13, and plain concrete 26. Target count equals the number of nonair cells and is nonzero.
An instance references an existing retained immutable definition and has the same private
owner. Its rotated box fits finite Y/Z bounds, uses normalized wrapping X, and cannot
overlap another active box. Rotation maps `(x,y,z)` to `(y,width-1-x,z)` per clockwise turn.

An empty never-used blueprint checkpoint is zero bytes. Otherwise its header is exactly
28 bytes: maximum allocated definition ID u64, maximum allocated instance ID u64,
definition count u32, active-instance count u32, and grass-initialization count u32.
Highwaters survive completed-instance retirement. Definitions follow in increasing ID
order, then active instances in increasing ID order. The identity/transform record is
exactly 37 bytes. Each active instance contains, in order:

| Field | Encoding |
| --- | --- |
| Identity/transform | 37-byte record above |
| Remaining target count | u32 |
| Phase | u8; 0 building, 1 materializing |
| Construction revision | u64 |
| Fulfillment bitmap | exactly `ceil(definition_volume / 8)` bytes |
| Target-bearing portion count | u32 |
| Portions | each chunk ID u32 followed by terrain revision u64, sorted by chunk ID |

Bit `index % 8` of byte `index / 8` marks that dense definition index fulfilled. Air-cell
and unused trailing bits must be zero. Remaining equals occupied targets minus set bits;
positive remaining requires building, and zero remaining requires materializing. The last
fill retains the materializing instance. Its portions cover exactly the canonical
nonempty target groups, including groups with no transfer. Revision zero denotes simulation
ownership; a nonzero terrain revision denotes world-data ownership. Only materializing
instances may have transfers. Construction revision equals fulfilled target count plus
transferred portion count. Complete instances have no active checkpoint record.

Grass obligations follow active instances, sorted by `(instance_id, chunk_id)`. Each is
49 bytes: identity/transform (37), chunk ID u32, and completion tick u64. It refers to a
retained definition and a soil-bearing target chunk; its completed instance ID is at most
the highwater and cannot also identify a live instance. This descriptor routes work and
supplies a deadline; cell lifetime is proved separately by per-cell markers. Definitions
remain retained; there is no deletion operation. Derived spatial/render indexes are rebuilt.

WAL operations have no native struct framing or padding. Parse to the exact section end;
reject unknown kinds, truncation, invalid references, reused IDs, duplicate fulfillment or
transfer, and progress directed at air/out-of-range cells. Ordered operations may create,
fill, transfer, complete and initialize a site in one transaction.

| Kind u8 | Following payload | Total bytes |
| --- | --- | --- |
| 1 | Immutable definition record | variable |
| 2 | Identity/transform; targets initially pending | 38 |
| 3 | Instance ID u64, dense definition index u32 | 13 |
| 4 | Instance ID u64, chunk ID u32, terrain revision u64 | 21 |
| 5 | Instance ID u64, completion tick u64, soil-group count u32 | 21 |
| 6 | Instance ID u64, initialized chunk ID u32 | 13 |

Kind 3 changes one bit, remaining count and construction revision. Kind 4 transfers an
entire canonical target group exactly once, at a nonzero terrain revision. Kind 5 requires
all targets fulfilled and all groups transferred; it retires the instance, frees active
quota, and creates exactly the declared number of soil-group obligations. Kind 6 retires
the matching grass obligation after its matching cell markers have been activated.
Normal fulfillment never rewrites immutable definitions or complete bitmaps. Checkpointing
may encode the full bitmap and portions.

Preflight validates and allocates touched operations before the commit footer. Publication,
raw terrain, timers, player inventory and obligations share one durable transaction/capture
boundary; recovery publishes only fully verified committed sections. Before gameplay,
pending targets and fulfilled untransferred targets must be raw air. Transferred targets
must exactly match the bare definition material; grass and legacy packed dirt do not count
as transferred dirt. A portion's terrain revision cannot exceed the raw chunk revision.

Defaults permit 1,048,576 cells per definition, 4,096 definitions and active instances,
4,096 grass obligations, a 64 MiB encoded checkpoint and a 16 MiB/1,048,576-operation WAL
section. Full grass-obligation capacity defers completion without discarding accepted work.
These are configurable resource policies, independent of the service's 256 MiB native
construction-container estimate and 128 MiB source-snapshot bound. Checked arithmetic and
declared wire widths still apply. Preflight failure leaves the transaction unpublished.

## Snapshot Integrity

Use these literal ASCII checksum-domain prefixes, each including exactly one trailing zero
byte (`\0` below denotes that byte, not two printable characters):

| Checksum purpose | Domain prefix |
|---|---|
| Chunk record | `ZGW-CHUNK-1\0` |
| WAL segment header | `ZGW-WALHDR-1\0` |
| WAL transaction | `ZGW-WALTX-1\0` |
| Snapshot-zero anchor | `ZGW-INIT-1\0` |
| Base physical checksum | `ZGW-BASE-1\0` |

Prefixes are hash inputs, not repeated serialized record fields. The suffix `1` versions
the hashing contract, independently of the overall save-format version; adding a material
does not itself change these prefixes. Use BLAKE3-256 for all five checksum purposes; the
algorithm is a format contract, not a runtime setting. Exact coverage, with `||` meaning
byte concatenation, is:

| Digest | BLAKE3-256 input |
| --- | --- |
| Chunk | Chunk domain prefix `||` world UUID `||` record bytes preceding its checksum |
| WAL header | WAL-header domain prefix `||` header bytes preceding its checksum (88 bytes initially) |
| WAL transaction | Transaction domain prefix `||` complete validated WAL header (120 bytes initially, including its checksum) `||` transaction bytes preceding its digest |
| Base physical | Base domain prefix `||` every base-file byte preceding its final 32-byte checksum |
| Snapshot-zero anchor | Initial-anchor domain prefix `||` canonical initial fields listed below |

Transaction coverage includes its header, global state, full player records, blueprint
length prefix and operations, pending-work length prefix and keys, warehouse and extraction-zone
prefixes with any warehouse replacement or zone update bytes, chunk records
with their checksums, and the commit footer's marker, total length, and repeated sequence.
Only its final digest is excluded. The included segment header binds world, segment, format,
and segment predecessor; the transaction header binds the immediately previous committed
sequence/digest. Verify the segment header independently before using it in this input.
The base physical checksum includes the finalized header, incorporated logical digest,
descriptor, global state, index, blueprint length/checkpoint, pending-work length/keys,
warehouse and extraction-zone lengths and snapshots, and
all player/chunk records with their record checksums.

Use one chained digest per committed snapshot transaction. Validate footer identity/length
as well as the digest. Append hashing processes the fixed segment header and new transaction
bytes, without rereading prior transactions; recovery verifies each retained transaction.
The chain proves a valid linked prefix; stored predecessor digests cannot replace validation
of earlier payloads. Base compaction preserves the incorporated logical snapshot digest as
the chain anchor, while a separate physical checksum protects the rewritten base contents.

The snapshot-zero anchor hashes the following concatenation in order, with all integer
fields encoded little-endian and all variable contents using the confirmed record schemas:

```text
ZGW-INIT-1\0 (including its trailing zero byte)
World UUID (16 bytes)
Save-format version (u32)
Snapshot sequence (u64 = 0)
World descriptor length (u32), followed by descriptor bytes
Global-state length (u32), followed by global-state bytes
Player count (u64)
Player-section length (u64), followed by player records sorted by player ID
Blueprint-state length (u64), followed by canonical blueprint checkpoint bytes
Pending-work length (u64), followed by canonical pending-work keys
Warehouse-state length (u64), followed by canonical warehouse/delivery snapshot bytes
Extraction-zone length (u64), followed by canonical zone snapshot bytes (`ZGEXTR03`)
Initial override count (u64), followed by chunk records sorted by chunk ID
```

The domain is included once. Counts, record lengths, and canonical ordering make the input
unambiguous. Initial chunks retain their independent checksums, which do not depend on this
anchor. Exclude physical offsets/index, base total size, the anchor field itself, and the
base physical checksum to avoid self-reference and physical-placement dependencies. An
untouched generated world has zero initial overrides. Store the resulting digest in the
snapshot-zero base and reference it from the first WAL segment; install both with the
existing synchronization protocol before acknowledging journal snapshots.

## Metadata Semantics and Size Bounds

The initial independent section limits are:

| Section | Entry limit | Identity/correspondence rule |
| --- | --- | --- |
| Construction markers | 32,768 per chunk | Unique cell index in 0-32,767 |
| Pending transformations | 32,768 per chunk | Unique cell index in 0-32,767, irrespective of event kind |
| Custom-block records | Number of custom cells, at most 32,768 | One record per byte-255 cell in x-fast block order |
| Food crates | Number of food crate cells, at most 32,768 | One record per material-28 cell, sorted by cell index |
| Trees | 63,536 | One descriptor per intersecting root, sorted by root X then Y then Z |

Uniqueness is local to a section. A construction marker and a timer for the same cell are
valid together; do not impose a shared 32,768-entry limit across all sections. Multiple
timer records for one cell are invalid; rescheduling replaces the prior pending event
under the existing gameplay semantics. Custom record association follows block order,
rather than requiring a second stored cell-index list. Validate the schema of each custom
type and reject missing, extra, truncated, or unsupported records.

Schema version 1 uses these payload records, in the stated field order, little-endian and
without padding:

| Section | Entry fields | Serialized entry size |
| --- | --- | --- |
| Construction markers | Cell index u16 | 2 bytes |
| Pending transformations | Cell index u16, kind u8, deadline tick or lifetime token u64 | 11 bytes |
| Custom blocks: unformed adaptive road | Custom type u8, road state u8 | 2 bytes |
| Custom blocks: formed adaptive road | Custom type u8, road state u8, high endpoint [3]u32, downhill direction u8, formation length u32, section index u32 | 23 bytes |
| Placed food crate | Cell index u16, 12-byte crate item, placement lifetime u64 | 22 bytes |
| Tree descriptor | Canonical root [3]u32, shape ID u8, quarter-turn u8, lifetime u64 | 22 bytes |

Construction and timer payloads contain no additional entry count: divide the section length
by 2 or 11 respectively, rejecting a remainder or count above 32,768 before allocation.
Cell indices use x-fast order and must be below 32,768 despite their u16 storage width.
Food lifetimes are nonzero and at most the chunk revision. A crate may be due at
capture. The saved anchor determines expiry, and the lifetime fences deferred removal.
Transformation kind 0 is removed and rejected. Kind 1 is `grow_grass`, whose u64 is an
executable logical deadline. Kind 2 is `initialize_grass`, accepted only on raw bare dirt
(ID 2) with a nonzero construction lifetime token. Reject all other kinds. Kind 2 never
runs as an ordinary timer and has no deadline. A durable completion obligation activates
only a matching cell's token and starts its grow deadline at `completion_tick + delay`.
Cell replacement or cancellation destroys its old marker, preventing stale obligations
from initializing a later cell lifetime.

Custom type 0 denotes an adaptive road. Road state 0 is unformed/adaptive and has no further
fields; state 1 is a formed slope and has the remaining 21 bytes listed above. Reject unknown
types/states. Direction IDs are 0 positive_x, 1 negative_x, 2 positive_y, 3 negative_y;
reject other values. The high endpoint uses world block coordinates in x/y/z order and must
fit the saved world layout. A formed length must be positive and the section index must be
less than that length. Retain the formation ownership fields for correct later edits; derive
heights from length and section as in the current road model, without storing floats. Custom
cell indices remain implicit in block order. Parse exactly the expected number of custom
records and consume the section exactly, rejecting truncation or extra bytes.

The tree section begins with the catalog version (u16, currently 1) and record count
(u16). A generated adult uses lifetime zero. The root owns the logical tree and
other intersecting chunks repeat its descriptor. Require known shapes, a valid turn
and a nonempty intersection with this chunk. Every living trunk cell must belong
to exactly one descriptor. Every saved leaf must be covered by at least one
descriptor. A descriptor can remain after its local leaves are pruned. Validate
bare dirt below any same-chunk root. The empty list occupies 13 bytes with its
section header. A missing or malformed list fails validation.
[Chunk tree codec](../../src/voxel_app/persistence/trees.zig)

The serialized bounds are:

| Section | Maximum entries | Maximum payload | Including its 9-byte header |
| --- | ---: | ---: | ---: |
| Construction markers | 32,768 | 65,536 bytes | 65,545 bytes |
| Pending transformations | 32,768 | 360,448 bytes | 360,457 bytes |
| Custom blocks (all formed roads) | 32,768 | 753,664 bytes | 753,673 bytes |
| Placed food crates | 32,768 | 720,896 bytes | 720,905 bytes |
| Tree descriptors | 63,536 | 1,397,796 bytes | 1,397,805 bytes |

Food crate rows and custom block rows correspond to disjoint cells. A tree root
can be at most three cells beyond either horizontal face or twelve cells below the
chunk. Its maximum candidate region is `38 * 38 * 44 = 63,536` roots. The
conservative combined metadata bound is `32,768 * (2 + 11 + 23) + 5 * 9 + 1,397,796
= 2,577,489` bytes. The maximum chunk record is `58 + 32,768 + 2,577,489 =
2,610,315` bytes. These caps bound serialized data. Allocate for actual entries.

Use checked arithmetic and retain the u32 local-length/record framing constraints. Native
struct padding and allocated capacities do not determine serialized size. Validate
declared lengths/counts before allocating and require exact section consumption. Derive
version-specific byte bounds again when custom types or section schemas change; these
initial caps must not accidentally reject future supported schemas or optional extensions.

Existing allocators serve valid metadata within the allocation budget; allocation strategy
and budget do not change semantic limits. The trusted material-enum policy in R50 does not
waive these metadata structural checks.

