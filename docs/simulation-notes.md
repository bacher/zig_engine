# Simulation notes

These notes capture gameplay intent, constraints, and architecture decisions for the upcoming simulation. They accompany the [game vision](game-vision.md) and [design principles](../DESIGN_PRINCIPLES.md). Construction ownership, warehouses, and extraction zones share an implemented save boundary. Automatic quarry supply now runs on that shared executor; the broader economy, routing and other supplier allocation remain planned. These notes retain alternatives where no choice has been made; the selected first-version warehouse execution does not determine the full economy's scaling architecture.

The [open questions](simulation-open-questions.md) track remaining decisions. The implemented foundation follows [construction ownership first, then warehouses](../specs/features/construction-state-ownership.md#q8--construction-first-then-warehouse-integration), sharing the simulation-state and capture boundary while retaining distinct records, world-query semantics, and publication policies. The [warehouse specification](../specs/features/warehouses.md) settles first-version storage behavior; full logistics allocation and other marked follow-ups remain separate work.

## Primary scenario and player intervention

The long-term goal is fully automated extraction and resource processing, production of construction materials and tools, logistics, and construction of large numbers of buildings and structures worldwide, including megastructures. Players can participate directly in building and carrying resources, but this becomes of little practical value as the economy develops. Prioritize throughput over latency primarily in world simulation and the world-data service directly supporting it. World rules and execution conditions should minimize waiting and coordination for simulation threads so late-game activity across the whole world can sustain its intended pace.

Without player intervention, the simulation should not pay synchronization overhead specifically for coordinating with player actions. When a player and the simulation concurrently make conflicting edits to the same blocks, simulation edits always win. This strengthens the earlier allowance to favor the simulation into a required guarantee for these conflicts.

Simulation logic should benefit from that guarantee: it must not need rollback handling for losing an edit conflict to a player. The guarantee must be established by the future coordination model, rather than assumed while conflicts remain possible. Handling player edits, conflicts between simulation workers, and unrelated failures still needs design; this rule does not imply that every simulation action is infallible.

## First simulation prototype

The first playable simulation result is the automated quarry-to-warehouse chain: choose
an eligible destination, accept extraction and delivery as one task, remove the source,
finish the extraction phase, and hand the yield over to warehouse stock. Use the agreed
[quarry rules](#automated-extraction-and-delivery-to-storage), including demand, capacity
reservations, extraction concurrency, and material-dependent timing. This scope resolves
**SIM-01** and defines the planned first prototype.

The [durable authority slice](validation/durable-quarry-jobs.md) is implemented: an
internal executor request can start one job, and the common clock completes its
extraction and haul phases with no observers. The [current save format](../specs/formats/world-persistence-v1.md) recovers its source,
cargo, promise, phase and schedule together with the quarry mode. Player-accessible
[quarry Stop/Enable](validation/quarry-stop-enable.md) is implemented. The
[automatic scheduler](validation/automatic-quarry-scheduling.md) now starts real jobs
from ordinary registrations and demand in gameplay and controlled headless worlds.
[Regional task observation](validation/regional-quarry-jobs.md) now delivers both phases
and authoritative completion through ordinary game chunk subscriptions. The
[measured speed and overload HUD](world-clock.md#measured-speed-and-player-feedback)
completes the first prototype's software feedback scope in ordinary gameplay.
NPC presentation remains deferred; representative mixed-economy and reference-PC
acceptance remain under **SIM-02** and **SIM-03**.

Transport ignores terrain and uses the direct-displacement time calculation.
The current simulation adds local food payment to this quarry scenario, automatic
construction, workbench production and freight, and warehouse transfers.
[Food specification](../specs/features/food.md)

Save and load must work partway through extraction and partway through delivery. Restore
the task's phase, assigned and actual start times, accepted schedule, cargo, paid status,
destination reservation, obligations, and occupied extraction places coherently with the
removed source and warehouse stock. Resume remaining work without repeating extraction,
creating a second yield, reserving twice, or adding offline progress. Resume active regions
without scanning the whole world. Concrete records, indexes, and recovery mechanisms remain
under **SIM-13** and **SIM-08**.

Each quarry task identifies the source cell, original material, cargo type and
quantity, destination warehouse and exact delivery cell. Its authoritative phase,
assigned and actual start times, deadlines and simulation-time reference let the
client distinguish extraction from hauling and recover the current travel position.

Clients must receive current task state when observing already-running work, including
after loading, and learn when work has authoritatively completed or left their observed set.
An elapsed deadline alone does not prove completion or warehouse handover. Task data must
be available through the real client boundary. The regional protocol bounds discovery
and publication in observed areas while simulation advances worldwide.
[Regional protocol](validation/regional-quarry-jobs.md)

A client can discover a delivery from either endpoint or from a chunk along the
straight flight between their cell centers. X follows the shortest wrapped displacement,
with positive X for a half-world tie. Quarry hauls and construction deliveries use
the same rule. A player joining near the middle receives the original job identity
and schedule even when both endpoints are outside their subscriptions. Overlapping
chunk subscriptions yield one client task. The regional index derives the route from
the saved endpoints. Travel time and resource accounting still use the accepted job.

During hauling, the client draws one textured cube per visible delivery. Its side is
half a block. Its center interpolates along the straight segment on the common
simulation clock, at the same speed in player and spectator modes. Terrain can hide
the cube during part of its flight. The cube has no collision, targeting or support.
On arrival it stays at the endpoint until handover, installation or cancellation.
Cancellation removes it immediately, including when the cargo is refunded.
Reopening the world or joining mid-flight shows the current phase and position.

A baseline identifies already-running work; an accepted change identifies a newly
accepted task. Both carry the original assigned/actual starts and deadlines. A
client receives common simulation-time refreshes without all job rows being resent.
Missed history replaces the observed set from a current baseline; a missing row
means forgotten state, while only an explicit completion reports a successful
handover. Clients never complete a task from elapsed time. Observation cuts advance
independently of that time; regional freshness fences survive resync. Bounded
terminal identities and cut-fenced reclamation prevent delayed data from reviving a
completed job across regions, while current work can continue to install.

Prototype acceptance must demonstrate the full source-to-stock transition, save/reopen
during each phase without duplicate effects, and client access to active task state and its
completion without rendering NPCs. The [headless workload baseline](validation/quarry-workload.md)
measures real automatic work, capture and restore at shipping limits; its first ceiling
was the 4,096 retained-delivery cap.
[Immediate retirement](validation/completed-delivery-retirement.md) bounds the ledger by
simultaneously active jobs rather than completed history. The subsequent
[production capacity change](validation/worldwide-active-capacity.md) raises its worldwide
default to 131,072 combined quarry work/delivery jobs and the task image to 16 MiB, while
retaining 4,096 warehouses and the existing save budgets. Local measurements use ordinary
controlled/headless/live constructors and paused reopen. The design target still counts
all eventual extraction, hauling, production and building together across the world.
Sustainable mixed-economy workloads and numerical budgets remain under **SIM-02** and **SIM-03**.

## Local workforce and client-side NPCs

NPCs do not need to exist persistently in the simulated world. Work can begin automatically once its prerequisites, including the necessary resources and food, are satisfied. There is no additional requirement to find an individually available worker, bring that worker to the job, or return them afterward. The local workforce model does not introduce a separate finite pool of free NPCs as a start condition.

The simulation tracks work and delivery state, including cargo, resource payment, schedules, and progress. Later clients visualize these tasks with NPC models; the first prototype supplies task data without rendering them. A continuously operating workstation may keep the same visible worker across successive operations. For a delivery, a courier model may appear, visually approach the pickup point, and show the transport. After completion, it may walk away and disappear or be reused for a nearby delivery starting at that time.

Appearance, approach, departure, and model reuse are presentation choices. They must not delay authoritative task starts or completion, add food costs or empty journeys, or determine whether work can begin. Reusing a nearby model is optional; a new delivery never waits for one to become available. Separate clients may make different presentation choices without changing the shared simulation.

The 100,000-active-NPC scale target therefore refers to concurrent work and delivery tasks represented by NPCs, not persistent characters or a requirement to render them all. Local infrastructure and resource prerequisites still matter; no NPC allocation system or visualization implementation is selected here.

## Participants and process boundaries

There are three participants:

- **Players** issue actions primarily to the world-data service. Direct delivery of some events to the simulation is an option to consider, not a selected interface.
- **World-data service** accepts changes from players and the simulation and distributes up-to-date chunk data.
- **Simulation** maintains its own state, relies on world-data service data, and communicates primarily with the world-data service. Player edits may affect it, but coordinating with those edits should not dominate its processing cost.

Player action handling currently runs in the same OS process as the game and the existing simulation logic. Future multiplayer clients will interact with the server through asynchronous messages over the network. Player interaction therefore cannot depend on in-process synchronization between client and server.

The world-data service and simulation will remain together in one server process. They may use in-process synchronization, including atomics, semaphores, and mutexes. This is a process constraint, not a choice of threads or synchronization primitives.

Client threads that provide the player experience may use a more balanced throughput/latency policy and prioritize responsiveness where it does not degrade overall system performance or sustainable simulation throughput. This applies to current in-process clients as well as future network clients. Their requests and subscriptions must not overload the world-data service: client pressure on that shared layer can delay simulation work even when the simulation itself has not changed. Specific budgets and coordination mechanisms remain open; the [design principles](../DESIGN_PRINCIPLES.md#prioritize-throughput-over-latency) define the priority.

## State ownership and publication

Each mutable fact needs a clear authoritative source and a defined way to coordinate changes. This does not require a single global owner or a total order for independent events. The selected responsibility split for the planned simulation is:

| State | Responsible component |
| --- | --- |
| Base terrain, including immutable deeprock, chunk storage/loading, and terrain publication | World-data service |
| Active construction target cells, their physical contents, progress, and saved state until handback | Simulation on the service executor |
| Extraction zone bounds and remaining mutable blocks | Simulation on the service executor |
| Accepted operations and deliveries, their timing, paid costs, and obligations | Simulation |
| Persistent warehouse objects, stock, incoming capacity, configuration, geometry, and lifecycle | Simulation |
| Indexes for discovering work, dependencies, and routing | Simulation, updated from relevant world changes |
| NPC models, animation, and visual movement separation | Client |

Simulation should process its own task state without repeatedly querying the world-data service for information already established. A delivery can retain its completion time and paid status without reading the route's blocks again while it progresses. Query world data when a decision actually needs it, subject to the existing condition-check policies. The [warehouse authority decision](../specs/features/warehouses.md#q16--simulation-owned-warehouse-state-versus-pallet-owned-metadata) places stock, aggregate incoming promises, active capacity, geometry, and lifecycle in a persistent simulation object addressed by WarehouseId. World-data retains physical pallets/base terrain and derived per-chunk identity/bounds claims. Accepted deliveries own cargo removed from available stock. The central layout origin serves bounds/hash arithmetic only; no pallet owns inventory. [Q17](../specs/features/warehouses.md#q17--player-inventory-and-manual-warehouse-transfers) retains player inventory in world-data service, preserving ordinary terrain/inventory transitions. Manual warehouse transfers must update both owners coherently. [Q18](../specs/features/warehouses.md#q18--atomic-transfers-and-coherent-durable-capture) accepts coherent live commit and a common durable capture without per-item disk synchronization. Q22 selects the shared executor used by the implemented warehouse records, transfers, publication, and capture. Automatic quarry jobs use this executor and resource boundary; broader simulation access and scheduling remain design work. Do not introduce independently writable copies of the same resource count.

Exclusive mutation access for a batch of work is an accepted design direction: an executor may receive the right to modify a defined set of data, perform several changes, and publish the result with less per-edit coordination. This does not select chunks as the ownership unit, permanently bind data to a thread, or choose a lock or messaging mechanism. Component responsibility remains distinct from temporary write access; a simulation executor may modify world-data service data through such a grant without creating a second authoritative copy.

Before granting exclusive mutation, account for all users of the data, including persistence, loading, and other simulation tasks. Player distance alone does not establish exclusivity. Safe readers, data lifetime, unloading, cross-boundary operations, and transfer or revocation of access still need a concrete design. The earlier distant-chunk proposal remains a candidate within these constraints.

Client publication may batch multiple changes; each operation need not wait for synchronization with clients. Resource ownership and accepted obligations must remain coherent in authoritative state while publication lags. Delayed client views cannot authorize duplicate consumption or duplicate results. This permission does not select a publication format or relax the established per-feature consistency rules.

Compare a simple execution baseline with parallel processing of independent regions under exclusive write access in the prototype. Central orchestration and message-only worker communication remain candidates to measure, rather than mandatory boundaries. These responsibility and access principles partially resolve **SIM-08**; ownership units, threading, cross-boundary coordination, safe access, publication, and the scheduling mechanism remain open. The current common-clock boundary is described in [the world-clock implementation](world-clock.md).

### Initial warehouse execution

[Warehouse Q22](../specs/features/warehouses.md#q22--initial-execution-of-simulation-owned-warehouses)
selects separate world-data/simulation modules on the existing service executor for the first
warehouse implementation, subject to representative load validation. Independent executors and
partitioned simulation remain alternatives. This choice keeps canonical simulation records and
persistence responsibilities separate while executing mutations serially; automatic simulation-only
operations use local APIs. It does not establish capacity for the full economy.

The current service also handles terrain and surface publication, so sharing its executor can
couple simulation progress to that work. Bounded scheduling, explicit conflict precedence,
safe capture/source holds, and representative mixed-load measurement are necessary. A single
worker does not provide retry deduplication or protect asynchronous readers automatically.
Moving to separate executors later still requires access, ordering, and lifetime design.

[Warehouse Q23](../specs/features/warehouses.md#q23--command-identity-and-retry-lifetime)
selects live-session external command identity and bounded duplicate recognition, with fresh-session
state resynchronization after restart/reload rather than a durable per-click response history.
Session changes do not silently cancel admitted commands or automatically replay them with new
identities. This client protocol does not replace persistent simulation task, cargo, reservation,
and completion accounting. [Q24](../specs/features/warehouses.md#q24--warehouse-object-subscriptions-and-client-retention)
selects independent object subscriptions, compact complete snapshots, and functional client
retention. [Q25](../specs/features/warehouses.md#q25--incremental-publication-follow-up) defers
evaluation of increment/decrement or hybrid publication while retaining full initialization
and resynchronization. This is a transport optimization, not a change to stock authority or
resource effects, and it does not block first-version warehouses.

## Construction storage and accounting tradeoffs

Manual warehouse transfers are expected to be negligible relative to automatic work.
Frequent construction makes simulation/terrain interaction a primary workload.
[Q18](../specs/features/warehouses.md#q18--atomic-transfers-and-coherent-durable-capture)
accepts coherent live transitions plus shared save capture/WAL without disk synchronization
per item. Its implementation must prioritize automatic work.

The [construction state ownership spec](../specs/features/construction-state-ownership.md)
implements actual simulation ownership of nonempty blueprint targets and later materialization
into current world-data chunks. Cells outside this site's targets retain their existing owner;
that can be world-data or another site whose fulfilled targets supply support. Targets stay
air in base terrain while simulation owns them; chunk references plus immutable definitions
provide discovery without in-cell markers. Full-lifetime membership retains fulfilled targets
through materialization, alongside a separate pending-target index.

Clients fetch shared immutable definitions and subscribe to per-instance progress snapshots
and batched deltas. Physical reads and constructed-cell enumeration compose both owners;
missing required state is unknown. Base terrain no longer needs retransmission for each fill.
GPU representation remains independent of this contract.

The lifecycle is `building → materializing → complete`. Bounded target-chunk patches preserve
intervening terrain edits, and the frame/active-site restrictions stay until all portions
transfer. Blocked portions yield so ready sites progress and retained work resumes after recovery.
Client geometry switches per chunk when its static replacement is installed for display;
collision/interaction can adopt coherent data earlier. Server completion does not wait for clients.
Shared capture preserves partial transfers and resources coherently without per-block disk
synchronization or a final structural scan.

[Q6](../specs/features/construction-state-ownership.md#q6--soil-and-compact-physical-state)
removes the loose/compacted soil distinction but retains world-data grass. Application clears
grass/cancels growth below miniatures once; soil targets stay bare without timers throughout
building and materializing. World-data initializes ordinary growth on exposed soil after the
whole site completes, with coherent pending work and deadlines. Definition plus progress still
describes simulation-owned target materials. Manual and timed soil compaction are removed.

[Alternatives](../specs/features/construction-state-ownership.md#q2--ownership-and-execution-alternatives)
retain whole-box ownership, queued world-data operations, and site-defined legal actions with
technical access to all data needed for a batch. Measure composed reads, publication, saves,
active-site memory, and completion bursts alongside fulfillment throughput; no advantage over
those alternatives has yet been demonstrated.

[Q20](../specs/features/warehouses.md#q20--measured-exceptions-to-resource-accounting) authorizes
evaluating a specific best-effort boundary if rare resource discrepancies and useful savings
can be demonstrated. Conservation remains the baseline until such an exception is selected.
Report errors per relevant boundary operation and world-hour, accumulated drift, sample size,
and repeatable failure patterns; exercise retries, contention, capture, and crash recovery.
Resource loss is distinct from coherent rollback of unsaved progress, and neither licenses
unsafe concurrent memory access.

### Automatic delivery and installation at a construction site

Applying a blueprint starts the site's search for building materials. It can receive
finished products directly from an enabled workbench or draw stock from an enabled
warehouse, including stock delivered by quarries. Both dispatch and installation run
on the common clock with no players nearby.

An applied blueprint requests one matching block for each ready target. A target is
ready when it is pending, has no accepted builder, and passes the ordinary physical
blueprint placement check. A newly installed block can make another target ready,
including one in a neighboring site. A warehouse gaining stock can satisfy an
outstanding request. Process these changes in bounded batches, including in regions
with no players.

The construction scheduler chooses among ready cells in its existing order. For
the selected cell, prefer a direct workbench shipment that can start now, then
use the existing nearest eligible warehouse selection. With one builder slot
left, a cell ready for warehouse supply can go first when the site selects it
ahead of a workbench-supplied cell. With room for both, the site can start both
jobs. Both supplier kinds use the [whole-site range and actual work cell](#supply-reach-and-actual-haul-distance).

At dispatch, withdraw one item and claim the specific cell and a builder slot.
A warehouse sender also reserves a physical place for a possible refund.
A workbench sender claims its one-second departure interval and holds an
outbound obligation. The job owns the cargo until installation or cancellation.
A player can fill an unclaimed cell. Once dispatch succeeds, a competing
placement in that cell leaves the player's item in hand.
[Direct workbench allocation](../specs/features/direct-workbench-deliveries.md#choosing-a-shipment)

One site can have `max(1, round(width * length / 5))` active jobs. Width and length
are the horizontal dimensions of the site. Each job occupies its place from dispatch
through installation or cancellation. The common simulation clock supplies three
timestamps for client observation:

| Timestamp | Effect |
| --- | --- |
| Dispatch | Charge 20 food for installation plus the haul tariff at the sending warehouse or the workbench's middle plank. Start carrying the material from its pickup cell. |
| Arrival | The worker reaches the target and starts mounting the block. Travel uses the agreed displacement and directional food formulas from pickup to target. |
| Installation deadline | Three simulation seconds after arrival for every material. The executor can handle both phases with one deadline event. |

The cell remains physical air until the installation commits. A player or another
task may build above or beside it whenever existing physical neighbors support that
placement. Starting the mounting animation creates no support and imposes no additional
restriction on neighbors. A client observing a chunk along the delivery route, including either endpoint,
receives the same job identity and schedule. It can distinguish travel from mounting
when it joins mid-job or reopens a save. Reaching the installation deadline never confirms
success on the client. The authority publishes installation or cancellation after it decides
the outcome. [Regional construction task data](validation/regional-quarry-jobs.md#construction-deliveries)

At the deadline, check support with the same up-to-five physical neighbors as a
manual fill. Any eligible support suffices, even if the original sender is gone.
On success, install the cargo and release the cell claim, builder slot, source
obligation and any warehouse refund reservation together. If support is confirmed
lost, cancel the job and release its claims. A warehouse refund uses the reserved
place at the original warehouse even after Stop, active capacity reduction or
replenishment to target. A workbench return uses a free output slot at the original
workbench when cancellation commits, including at a stopped bench. Discard the
unit if the original registration is gone or if the workbench's output is full.
Food stays spent. Unavailable world data, a
temporarily busy service or save pressure defers the decision. Save/reopen
preserves accepted work, claims, cargo, any warehouse refund place and deadlines
in one cut. [Direct construction recovery](../specs/features/direct-workbench-deliveries.md#ownership-and-recovery)

## Simulation state and startup

The simulation maintains task state and indexes plus the simulation-owned warehouse, extraction-zone and construction-target records, according to the responsibility split above. Ordinary base terrain remains in world-data chunks. Opening a world must resume simulation in all areas containing active event emitters without scanning the whole world. The concrete representations and recovery mechanism have not been designed.

## World time and no offline progress

The world simulates while it is running and not paused. Closing the world or stopping its server stops simulation time. On opening a saved world, resume from its saved simulation time without adding time for the real-world interval while it was closed. There is no offline progress or offline catch-up.

Accepted work retains its saved progress and remaining simulation-time duration. If a saved delivery has one simulation minute remaining, loading that save after a day still leaves one simulation minute. Closing the world does not complete work or age resources through elapsed real time.

A future dedicated server can keep simulating without connected players while it is running and not paused. Disconnecting a client is distinct from closing or pausing the server's world. Downtime of the server itself earns no progress.

At normal load, one real second advances the simulation clock by one second. A 30-second production operation therefore takes approximately 30 real seconds. Under overload, the previously agreed coordinated slowdown may make simulation time advance more slowly. The length of an in-game day is a separate balance setting and does not redefine the seconds used by production and delivery tasks.

Task timestamps and durations use millisecond resolution. This specifies how precisely time is expressed, not how often the simulation runs: work may be processed in batches, and an event may be handled after its scheduled timestamp. The [late-processing rules](#late-processing-and-dependent-work) define dependent-work timing; numeric acceptance tolerances will be selected from prototype measurements under **SIM-03**.

Events must preserve causality and consistent resource accounting. Independent events with the same timestamp may run in any convenient order or in parallel; a dependent action cannot use an output before the preceding action has completed. If two tasks contend for the same last unit of food, only one may start. In the absence of a gameplay priority, the winner may depend on processing order. A global total ordering of independent events and identical replay of every concurrent outcome are not required. This does not remove already agreed priorities, including simulation precedence over conflicting player edits.

Single-player pause stops simulation time. Opening an individual player's menu in multiplayer does not pause the shared world; its owner or an administrator may explicitly pause it for everyone. A whole-process suspension, such as computer sleep or a debugger stop, likewise contributes no simulation time. Resume from the stopped simulation time without accelerated catch-up for the suspension interval, retaining already scheduled events and their simulation-time deadlines.

An individual worker falling behind or a task being processed late is not a suspension of the whole world. The following sections define delayed-work and coordinated-slowdown behavior. These gameplay rules resolve **SIM-04**. The [world-clock implementation](world-clock.md) selects a millisecond timeline, exact terrain conversion and one driver per mode, including a concrete heartbeat-gap suspension policy and its platform limits. The first coordinated controller now uses bounded quarry deadline, runnable-queue and authority-checkpoint evidence; the broader economy's scheduling remains open.

## Late processing and dependent work

The default for new work is to start at the current simulation time when processing successfully accepts it and consumes the required resources. If a predecessor was scheduled to complete at second 10 but is processed at second 12, a new five-second operation normally starts at 12 and is scheduled to complete at 17. The predecessor retains its scheduled completion time and paid cost; the delay affects when dependent work is accepted. This can reduce production rates, with different effects on short and long operations. Acceptable numeric deviations will be selected from prototype measurements under **SIM-03**.

Use an earlier assigned start for a narrow, cheap-to-evaluate dependency: the produced or delivered good is the sole prerequisite for the next operation, apart from food. Derive that start from the predecessor's scheduled completion, subject to the compensation limits below and without placing it before the good's logical production or arrival. In the example above, an eligible five-second operation is assigned start 10 and completion 15 even though it is accepted at 12. This exception is not a general permission to backdate any operation whose last missing ingredient has arrived; more complex resource dependencies always use the default start-at-processing rule.

Compensate at most **5 simulation seconds** and at most **half the new operation's duration**. For an eligible operation of positive duration `D`, accepted at simulation time `A` after its predecessor's scheduled completion `P`, use:

```text
compensation = min(A - P, 5 seconds, D / 2)
assigned_start = A - compensation
scheduled_completion = assigned_start + D
```

This applies when the prerequisite has completed and `A >= P`; it never anticipates a future prerequisite. Round compensation down if clock precision requires rounding, so neither limit is exceeded. At least half the operation's duration remains after actual acceptance. Compensation cannot make newly accepted work instantly complete or create a chain of already-overdue new operations. Uncompensated delay is not carried into that operation as additional catch-up credit. For example, a three-second operation accepted at 20 after its prerequisite completed at 10 gets only 1.5 seconds of compensation: assigned start 18.5, completion 21.5. A 30-second operation with the same delay gets 5 seconds: assigned start 15, completion 45.

Retain both the assigned simulation-time start and the actual acceptance/start time in task state, preserving the distinction through save/load and making it available to client presentation. A newly accepted compensated task must be visualized from its beginning, rather than seeking forward based on its assigned start. For a delivery, this includes the pickup at the source; compensation alone must not make a courier appear already carrying cargo partway along the route. Fit the normal operation animation into the remaining `D - compensation` simulation seconds, giving a compensation-induced playback factor of `D / (D - compensation)`, at most 2. Both timestamps let clients distinguish this case from work that was already running before they observed it. Purely cosmetic approach/departure remains governed by the existing visualization rules and cannot delay the authoritative schedule.

These limits prevent the simulation's compensation policy from skipping a new operation's visible beginning. They do not guarantee that a client receives its notification immediately. Presentation for late network updates, newly observed areas, and joining clients remains under **SIM-19**, without changing authoritative timing or making simulation depend on observers.

Food is deliberately treated differently: check and consume the full food payment at actual acceptance, without checking whether it existed at the assigned earlier start. Food arriving at 11 may therefore pay at processing time 12 for the operation assigned start 10. Inputs and food are still consumed consistently and exactly once before accepting the task or publishing its result. No payment means no accepted task; no resource may fund two tasks. The exception relaxes historical food availability, not resource ownership or accounting.

If processing cannot start the operation because food is missing, waiting for food becomes a separate cause of delay. When food later becomes available, start normally at successful processing/acceptance time with no compensation; assigned and actual start times are equal. Do not retain compensation credit from the earlier production or delivery. This differs from food already being available at the first processing attempt, where its historical availability remains irrelevant.

Do not introduce historical food-availability tracking, world-state reconstruction, or costly event ordering to support earlier starts. Only use dependency timing that is straightforward to derive from readily available information. If establishing eligibility requires complex resource reasoning, choose the default. Existing lifecycle rules, including rejection of new work by stopped objects, still apply. Destination-capacity requirements remain deferred to the warehouse specification; this exception does not waive them.

The start policy, food exception, compensation limits, two start timestamps, and overload rules below resolve the gameplay semantics of **SIM-05**. The 5-second compensation limit is separate from the 1–2 second allowance for selected condition checks. No scheduling architecture is selected.

## Coordinated slowdown and recovery

Keep normal simulation speed during brief processing delays and apply the late-processing rules above. Do not slow the entire world for every late event. Under a sustained capacity shortage, slow the common simulation clock throughout the world. Production, deliveries, and other processes governed by simulation time use that same time scale. This does not require simultaneous processing of events or a global barrier after each step.

At a sustained speed of 0.5x, ten simulation seconds take approximately twenty real seconds. Accepted tasks retain their simulation-time timestamps, durations, and paid costs; slowdown neither recalculates nor charges them again. The compensation cap remains five simulation seconds, which corresponds to ten real seconds at 0.5x, and the half-duration limit still applies. Camera, input, and interface responsiveness remain independent of the slowed world clock, subject to the existing shared-resource budgets.

When capacity recovers, return to normal 1x speed without accelerating the clock above 1x to catch up to elapsed real time. Simulation time not advanced during slowdown creates no debt. Accepted tasks and pending events remain intact and still require processing; recovery does not discard them. The bounded compensation rule continues to apply where eligible, but there is no additional recovery catch-up allowance.

Do not promise a fixed percentage of production-rate accuracy before the prototype is measured. At the target workload, compare expected and actual output for short operations, long operations, and complete production chains. Measure output relative to simulation time as well as effective simulation speed relative to real time, so intentional slowdown can be distinguished from inter-operation delays. Shared slowdown does not guarantee equal losses across industries; evaluate those differences separately.

Numeric production-rate tolerances are deferred to prototype acceptance criteria in **SIM-03**. The initial live controller selects 500 ms of deadline/runnable lag sustained for two running wall seconds, 25% rate reductions, and ten-percentage-point recovery probes after five healthy seconds at most 150 ms behind. It clears an episode only after a further healthy window at 1×. Its [operational contract and limits](world-clock.md#coordinated-overload-control) and [live evidence](validation/world-clock-overload.md) cover the current quarry service. Broader work budgets and future schedulers remain under **SIM-06** and **SIM-08**; these measured prototype thresholds do not close full-economy acceptance.

## Global overload feedback

Provide a world-level simulation-speed indicator and an unobtrusive warning for sustained overload. The speed indicator reports measured simulation-clock advancement relative to real time, averaged over a suitable interval: 75% means approximately 0.75 simulation seconds per real second. Show it separately from rendering FPS, and use measured advancement rather than only the requested clock-speed multiplier. Clock speed alone does not establish that every event is being processed promptly.

Brief delays should not trigger warnings. Use stable conditions for entering and leaving the overload state so the interface does not repeatedly switch between warning and normal states. Warn once when sustained overload begins and retain an indicator while it persists, without interrupting play or repeatedly displaying notifications. After sustained recovery, return the indicator to normal; a separate recovery popup is not required. The prototype uses the controller episode above, including its additional healthy dwell at 1×, independently of the measured percent.

Keep this feedback inexpensive through aggregate measurements; do not scan all objects or trigger additional prerequisite checks to explain overload. Detailed attribution to CPU, memory, disk, or world-data service contention is left to debugging tools for now, rather than promised as a player-facing diagnosis.

At this stage, overload feedback does not require object panels or per-object explanations of why an operation has not started automatically. Future panels may show missing gameplay resources, but their design is not selected here. Capacity-waiting statuses and distinctions between unchecked prerequisites and known shortages are not requirements for the current UI scope; reconsider them only when designing the corresponding interfaces.

**SIM-07 is implemented for the first prototype.** The independent common-clock
producer averages actual advancement over approximately four running seconds using
sixteen 250 ms buckets, after one second of fresh samples. A passive bottom-left
`Simulation speed: 75%` chip is separate from FPS and requested rate.
One persistent amber `Sustained simulation overload` line announces an episode and
remains through recovery probes, including measured 100%; it clears after sustained
recovery without a popup. Pause and remeasurement have explicit wording. The normal
loop resumes an unpaused world's clock before its first draw, usually showing the
measuring state;
the starting label is a fallback for a draw before that update.
Pause and heartbeat suspension reset the average; reopen restores no old samples
or episode. An atomic presentation value avoids per-frame authority requests or
simulation locks, and the chip reserves space above it for placement hints.
The [clock contract](world-clock.md#measured-speed-and-player-feedback) documents
rounding, exact window bounds and exclusions; [validation](validation/simulation-speed-indicator.md)
covers ordinary persistent/ephemeral entry points and real ImGui rendering.
Thresholds and window sizes are measured prototype tuning choices, not a guarantee
for the reference hardware or future production/construction schedulers.

## Bounded work and fairness

When processing capacity is insufficient, defer accepting new operations. Deferred work has not started: do not consume its resources or advance its operation progress while it waits. Preserve a way to reconsider it later so a capacity-related deferral cannot silently lose work. At eventual acceptance, apply the existing prerequisite, payment, and SIM-05 timing rules; waiting alone does not complete an operation. Quarry admission retains layer/material opportunities and event-driven wake queues; representation for other work remains unselected.

Already accepted operations and deliveries remain obligations. Queue pressure must not discard their cargo, completion, or production results. Give processing of accepted work, including completion and result handover, preference over accepting additional work, while ensuring that new eligible work continues to receive opportunities for admission. This is not an absolute priority that can indefinitely starve new work. Processing opportunity does not waive gameplay prerequisites or guarantee access to scarce materials.

Repeated notifications may be combined when their meaning is preserved. Several material arrivals at a workstation can often produce one pending request to reconsider its prerequisites. Every inventory change and completion must still be accounted for, and timing information required by SIM-05 compensation must remain available. Coalescing a request to recheck state must not discard the underlying resource transfers or accepted obligations.

All active regions must receive processing regardless of player presence. A large industrial area may legitimately need more CPU time than a single workstation; equal CPU allocation per chunk is not required. Continuous load in one region must not leave others without processing indefinitely. Player presence may prioritize delivery of visual data, but must not accelerate nearby production. Client requests and subscriptions to the world-data service need bounded budgets so they cannot displace simulation work.

These admission, obligation, notification, and fairness rules partially resolve **SIM-06**. Concrete limits for events, routing and deferred work, budget distribution between work classes and regions, bounded representation and retry of deferred admission, and client-request budgets remain to be designed and measured. Coordinate them with the common-clock slowdown policy and **SIM-03**, **SIM-08**, and **SIM-12**. The first quarry slice uses the shared executor, up to 256 scheduler examination units and 16 accepted starts per turn, with up to 128 due phase events before and after the client batch. It retains source queues, reverse warehouse supply links and separate read/retry/retention waits. These are initial bounds, not a sustainable mixed-economy result; the broader topology and signals from future schedulers remain open. The quarry controller and global feedback are implemented. See the [scheduler validation](validation/automatic-quarry-scheduling.md).

## Consistency of condition checks

Not every condition check requires a coherent world snapshot. For explicitly discussed cases, recent observations obtained at different moments may be sufficient, even when their combination describes a state that never existed simultaneously. A block already checked need not be checked again merely because it changed before the rest of the validation finished.

This permission must be evaluated for each check during feature design and implementation. A 1–2 second interval of inconsistency is an acceptable starting range for suitable checks, not a blanket tolerance for every rule. The relevant age runs from the observations through use of the result, including any queue delay. Each policy still needs to specify its time basis (real or simulation time), allowed age, and what happens if that age is exceeded.

Two examples establish the boundary:

- **Room recognition needs stricter consistency.** Accepting a room from a mixed observation of roof and walls is unacceptable if a broken roof leaves the room permanently classified as valid. Room validity must account for relevant world changes; a short reading window does not justify an enduring important rule violation. No validation or invalidation mechanism is selected here.
- **Blueprint surroundings may allow relaxed checks.** Suitability for applying a construction blueprint can be checked against recent mixed observations, accepting that concurrent changes to nearby blocks may violate ordinary construction rules. The exact checks and deviations must be discussed in that feature's design and implementation. This is a permitted direction for simplification, not a change to existing blueprint behavior or its specification.

Resource accounting remains consistent. Two operations cannot both spend the same last unit of food, and two deliveries cannot both claim the same cargo because a preliminary check saw it available. Permission for mixed observations applies to eligible condition checks, not to resource consumption or ownership changes.

Logical inconsistency also does not permit memory races, torn reads of compound state, or access to freed data. Avoiding a lock across an entire validation may be useful, but safe reading and writing still need to be established. No lock-free architecture is selected by these rules.

## Consume resources at start

Local coverage uses the closest points of the source and the operation, up to 60 m
along each axis with wrapped X. Baskets use their block center, workbenches their
middle plank center, warehouses their six-level body, and quarries their designated box.
At acceptance use food warehouses first, then baskets, nearest first within each group
with stable registration ties. Both enabled and stopped sources can pay. For food
freight, set aside the intended load before counting local stock and use it last to cover
any shortfall. Stop freezes gathering and allows basket exports. Stopped warehouses
finish accepted arrivals and suspend new journeys. [Food specification](../specs/features/food.md)

First apply the warehouse's scarce-material rotation, skipping jobs that cannot
pay in full. The selected offer joins other feasible jobs in the food queue.
Give each waiting object one start per pass and preserve wait age when skipping
an unaffordable job. Food freight has no special priority. A failed start advances
neither queue.

A nearby receiving warehouse can help pay for its own food shipment. Check demand
before payment. In addition to the [delivery efficiency tests](../specs/features/food.md#deliveries),
the edible arrival must exceed the receiver's own contribution.

All inputs and operating resources required for an operation or delivery are consumed in full at its successful start. For production, this includes the recipe ingredients and the full food cost. For delivery, the full food cost and any other required operating consumables are paid at departure. If the necessary resources are unavailable, the work cannot start.

The [late-processing exception](#late-processing-and-dependent-work) permits an assigned simulation-time start earlier than actual acceptance. In that case, consumption occurs at acceptance, before the task or its result is committed, and food need only be available at that processing moment. This is an explicit exception to historical payment timing, not permission to defer payment after acceptance.

Consumption and cargo transfers must remain consistent under concurrent work and player actions. A recent positive condition check does not entitle a task to resources that have already been spent or transferred elsewhere. The relaxed validation policy above does not permit double spending, duplicate cargo ownership, or partial accounting that starts unpaid work.

Started work does not reserve these resources for later consumption, consume them gradually, or pay again at completion. Later depletion of a source cannot interrupt already paid work. Food already consumed as payment can no longer spoil and invalidate that payment. This does not change spoilage rules for food still stored or carried as cargo.

Transported goods remain cargo: at departure they leave available source stock and belong to the delivery until handed over. They are distinct from resources consumed to perform transport. Saving and loading must preserve started work and its paid status without charging those resources again. This is a gameplay and persistence requirement; no resource coordination mechanism is selected here.

## Consistent task start and completion

Discovering eligible work and preparing a plan do not create an accepted obligation. Resource observations and a proposed route are preliminary: resources may be taken by other work before acceptance. Planning does not consume inputs or food, transfer cargo, or require an object to service the proposed operation. It may be deferred under capacity pressure. Confirm actual resource availability as part of successful acceptance; other condition checks retain their individually agreed consistency policies rather than requiring a new strict recheck of the whole world.

For the first version, accepting an obligation and starting the task form one logical transition. Do not introduce a separate accepted-but-not-started task state. A production start combines full input and food consumption, task creation with its timing, and registration of the participating objects' obligations. A delivery start combines full operating payment, removal of cargo from available source stock into the delivery's custody, task creation, and its obligations. For a warehouse destination it also reserves aggregate capacity under [warehouse Q3](../specs/features/warehouses.md#q3--destination-capacity-and-overflow-wh-01). Preliminary planning reserves nothing; a failed start leaves no capacity promise, partial payment, or cargo transfer.

Authoritative decisions must not treat a partially applied start as successful. A failed start must leave no partial consumption or cargo transfer; it must not leave paid resources without a task or create a task whose cargo remains available to another delivery. Resource contention may cause an unaccepted attempt to wait and retry. Existing simulation precedence over conflicting player edits remains in force. A compensated start still performs this transition at actual processing/acceptance time, even when its assigned simulation-time start is earlier.

Scheduled completion and application of its result are distinct: the scheduled time may have passed while the completion is still awaiting processing. Successfully applying completion is another coherent transition that accounts for the output or cargo handover, marks the task completed, and releases the obligations that were fulfilled. Do not charge inputs again. Successful cargo handover cannot leave the same goods owned by both the delivery and the recipient, or lose them between the two. A warehouse handover consumes that delivery's own capacity reservation while adding its cargo to present stock, preserving their combined capacity use. Service/data delays retain cargo and its promise until successful handover. Exceptional failures and the downstream obligations belonging to a production task remain under **SIM-16** and **SIM-15**.

Repeated processing is allowed, but repeated effects are not. Retrying the same logical start must not create another task or spend resources again; retrying the same completion must not produce another output or transfer cargo twice. Distinguish a retry from a new independent operation. The requirement applies to duplicate notifications and retries after an uncertain previous outcome; neither a message-delivery guarantee nor a concrete deduplication mechanism is selected here.

These are logical consistency requirements, including operations spanning ownership boundaries, not a requirement for a universal world transaction system or any particular lock or queue. Their implementation must preserve authoritative accounting while retaining the already allowed lag in client publication and eligible condition checks.

Saved and recovered task state, paid status, resources, cargo, and results must describe a coherent outcome of these transitions. This does not require synchronous disk persistence after every start or completion. Warehouse Q18 accepts a common capture cut and shared WAL, with coherent loss of recent unsaved progress permitted and no per-item disk synchronization. The [save policy](#save-cadence-and-crash-recovery) retains the current cadence without a hard crash-loss limit; concrete capture/recovery integration remains under **SIM-13**.

These task-boundary and duplicate-effect rules partially resolve **SIM-09**. Coordination across components and chunks, recognition of retries, and recovery from partial implementation failures remain to be designed with **SIM-08** and **SIM-13**. **WH-01** now selects aggregate warehouse capacity reservation at departure and reserved handover. [Warehouse Q2](../specs/features/warehouses.md#q2--what-does-active-capacity-restrict) fixes reduced capacity: target 4A, new admission within 6A including present stock and incoming promises, and preservation of existing stock/promises within the full 6N footprint. Capacity changes do not revoke accepted deliveries; A=0 blocks new additions while enabled outgoing work and manual draining remain possible. Exceptional gameplay failures stay under **SIM-16**; player cancellation of accepted work is excluded from the first version.

## Save cadence and crash recovery

For the first simulation prototype, retain the existing persistence settings: attempt
autosave every 60 seconds of monotonic real time while the world is open, including pause;
request base compaction every 600 seconds; and retain save-on-exit. Simulation tasks extend
the shared world capture/WAL boundary rather than acquiring an independent autosave path.

Keep the current 180-second overdue-save threshold while unsaved work exists, measured
since the last durable acknowledgement. Starting or retrying a save and releasing captured
sources do not reset that age. Overdue policy prioritizes completing a save and may permit
a visible capture-related pause in world changes while rendering and UI remain responsive.
Source release can resume live work before disk synchronization finishes.

There is no hard maximum crash-loss window and no new policy that halts all world progress
until a fresh save is durable. Slow or failed saves can extend possible rollback. Only a
durable WAL commit establishes recoverable progress, and its capture cut may precede its
acknowledgement: the time since acknowledgement alone does not measure the rollback window.

Recovery restores one coherent cut of terrain, simulation time, tasks, resources, cargo,
reservations, and player state. Post-cut progress may roll back together; recovery must not
leave partial transfers or duplicate effects. Measure capture/write cost, recoverable-cut
freshness, and simulation throughput at representative load under **SIM-03**. This settles
the cadence and loss-policy portion of **SIM-13**; task records, indexes, and concrete
capture/recovery mechanisms remain open.

## Workstation example

In the first workbench design, a concrete batch can start with three crushed stone and one cement
even when its output is full. It consumes the ingredients and applicable NPC food at
start. At completion it holds all four concrete until four output slots are free. A
blocked batch survives save/reopen and prevents the next batch from starting. When food
is the only missing prerequisite, the player can start one batch at player speed and walk
away. The next batch follows ordinary automatic rules.
[Workbench specification](../specs/features/workbenches.md)

Warehouse-bound deliveries still reserve aggregate destination capacity at departure.
Direct deliveries reserve an ingredient at the receiving bench or claim a site
target and builder slot. Production and hauling have separate conditions for acceptance.
[Warehouse Q3](../specs/features/warehouses.md#q3--destination-capacity-and-overflow-wh-01) ·
[Direct delivery rules](../specs/features/direct-workbench-deliveries.md#requirements)

Warehouse [Q15](../specs/features/warehouses.md#q15--courier-loading-and-unloading-points-wh-02)
defines pickup/drop-off candidates along every side of the base-level clearance halo,
excluding diagonal corners: at most twenty cells, independent of current stock or active
capacity. Its general route-aware policy requires a route to eligible endpoints under
the applicable courier traversal rules. First-version
[quarry deliveries](#automated-extraction-and-delivery-to-storage) and
[warehouse-to-warehouse deliveries](../specs/features/warehouse-balancing.md) use roadless
transport without terrain, endpoint-floor or walking-connectivity checks. For a warehouse
pair, select the side-halo endpoint pair with minimum agreed haul time and break ties by
the canonical wrapped (source X,Y,Z, destination X,Y,Z) tuple. Warehouse registration/manual
use does not require courier access. The cargo
transfer addresses the warehouse registration, not the courier's visual position or a
named storage slot. Subsequent endpoint/route loss follows the existing accepted-journey
policy and cannot block handover. These are warehouse endpoint contracts; remaining route
search, endpoint selection, caching, and supplier allocation belong to logistics design.

Relevant changes, such as input delivery or food becoming available nearby, must cause the prerequisites to be reconsidered. When all conditions are met and the workstation is enabled, production can start, consuming all recipe inputs and the full food cost at that moment. This describes the triggering behavior without selecting how checks are scheduled or combined.

A player may stop a workstation. It stops accepting new work, finishes already accepted operations and deliveries, and then stays inactive until explicitly enabled again. Materials arriving for accepted deliveries do not automatically restart production while it is stopped. An operation already in progress completes normally.

## Stopping is separate from dismantling

Baskets and food warehouses still supply local work after Stop.
A stopped basket also permits new exports of its remaining food, so an accepted
export must finish before unregistering. A stopped warehouse starts no trips.
[Gathering and food storage](../specs/features/food.md#gathering)

For the first simulation version, Stop is sufficient: there is no player cancellation
of already accepted operations or deliveries. Stopping future work preserves completion
of accepted obligations. This settles the cancellation-feature scope of **SIM-16**;
exceptional failures still require their own accounting/recovery rules.

Players must be able to withdraw an object from active simulation without destroying it. Stopping closes it to new work while preserving its participation in outstanding obligations until they finish. For example, a stopped warehouse still receives deliveries it has already accepted, but accepts no new ones. Stopping does not cancel accepted work or remove its destination.

Once outstanding operations and deliveries finish, the object remains intact and inactive. The player can later enable it again or explicitly dismantle it. Stopping does not queue automatic deletion, and dismantling is allowed only after the object has stopped and its outstanding obligations are complete. This avoids requiring a continuously busy object to become idle by chance before it can be taken out of service.

The [warehouse lifecycle decision](../specs/features/warehouses.md#q4--empty-is-not-obligation-free-wh-04) applies this rule to both incoming and outgoing automatic deliveries, keeps manual extraction available while stopping/stopped, and requires stopped, empty, obligation-free storage for unregister or material change. Material change preserves registration and stopped status; only explicit Enable reopens automatic admission. Accepted warehouse deliveries finish normally, and save/load retains the stopped intent and outstanding work.

Quarries implement this lifecycle through Shift+G and the existing client command ledger.
New registrations are enabled; a saved Stop prevents every new job acceptance, including
a queued candidate retried after Stop. Accepted extraction and hauling keep their promises
and finish through handover. Manual mining, permanent claims and structural guarantees
continue in either mode. Mode changes publish small claim metadata updates and share the
incremental zone save cut. [Implementation and validation](validation/quarry-stop-enable.md).

The scope of general production follow-up obligations, including later output-delivery work, remains under SIM-15. The [game vision](game-vision.md#stopping-reactivating-and-dismantling-objects) records the same lifecycle.

## Future warehouse Retire mode

Retire is planned after the first simulation version. It prioritizes evacuating stored
goods, with normal warehouses as the preferred recipients. Evacuation requires new
outgoing deliveries, so Retire is distinct from Stop's refusal of all new automatic work.

A normal warehouse in Retire may send goods over roads to other normal warehouses
without the 100-metre supply limit. This is an evacuation delivery, separate from ordinary
normal-warehouse balancing; balancing-only nearest-neighbor restrictions do not govern
this transfer. Other range policies remain under **WH-03** and **SIM-17**.

Retire preserves accepted incoming and outgoing deliveries, their cargo, and capacity
promises. An accepted arrival may add goods that then need evacuation. All new evacuation
deliveries still require ordinary destination capacity reservations and lifecycle admission.
Priority alone does not waive those checks or authorize discarding goods. Empty stock
with outstanding obligations is still insufficient for unregister or dismantling.

Before implementation, **WH-06** must settle new incoming admission and replenishment
demand while retiring; role exceptions, especially requesting warehouses' normal export
prohibition; which fallback recipients are allowed; whether receiving buffer space above
the normal target may be used; priority arbitration; and entry, cancellation of the mode,
and transition after evacuation. No automatic deletion or completed-evacuation mode change
is selected. These future decisions do not expand the first prototype.

## Event-driven demand and supply matching

Use a hybrid logistics model: consumers retain demand, sources retain available supply
or eligible work opportunities, and relevant changes on either side trigger matching.
Demand and supply are facts that persist while unmatched, rather than one-shot messages
whose unsuccessful handling loses the opportunity to start work.

| Link | Primary demand or supply origin |
| --- | --- |
| Quarry to warehouse | A ready quarry offers an eligible extraction opportunity and seeks the nearest eligible warehouse with demand |
| Warehouse to production | The production facility requests its required input materials |
| Production to warehouse | A finished result creates an offer for outbound delivery |
| Warehouse to construction | The construction site requests required materials |
| Workbench to workbench | A workbench requests the missing ingredients for one batch and nearby benches offer finished stock |
| Workbench to construction | A ready cell requests one block and nearby benches offer matching finished stock |
| Warehouse to warehouse | Stock, demand, role restrictions, and balancing rules determine eligible pairs |

An extraction offer is not yet an extracted item or accepted task. Production and its
outbound delivery remain separate jobs; this matching model does not decide production's
output-slot policy or how much input a facility buffers in advance.

An existing warehouse deficit can start work when a quarry's extraction place becomes
free; an already ready quarry can start when warehouse demand appears. Stock availability,
finished outputs, lifecycle changes, and other relevant prerequisites likewise cause affected
work to be reconsidered. Combine repeated notifications and process matching in bounded
batches. Find eligible candidates through scoped indexes or reusable search results without
polling unchanged objects, broadcasting every deficit to all sources, or scanning the world.

At acceptance, coherently commit the source effects, cargo ownership, required operating
payment, and destination capacity reservation where required. Account for accepted incoming
quantity against remaining demand. A warehouse's incoming promises count against demand
but cannot be offered as available source stock. A failed or deferred match creates no
accepted obligation and leaves unmet demand discoverable for later reconsideration.
Accepted work retains its existing accounting, completion, and retry guarantees.

When several eligible quarries compete for the same warehouse deficit, the first
successfully accepted task gets the demand, including its incoming-capacity reservation.
Preliminary planning or starting a check creates no priority or reservation. After each
acceptance, later starts use the remaining demand; if it is exhausted, they wait or consider
another eligible destination under the existing nearest-warehouse rule.

Use bounded processing batches and give different quarries and regions opportunities to
progress. This is scheduler fairness, not a guarantee that scarce demand is divided equally.
There are no quarry allocation quotas or additional requirement that a warehouse choose
its nearest quarry; each quarry still chooses its nearest eligible warehouse from the
actual work cell.

Permitted transfer directions and role preferences apply regardless of which side triggered
the search. Matching is a logical responsibility of simulation; its concrete queues, indexes,
priority arbitration, ownership, and execution topology remain under **WH-03**, **SIM-12**,
and **SIM-08**. The first prototype implements the quarry-to-warehouse case; other links
enter scope with their respective features.

## Supply reach and actual haul distance

For quarry extraction and construction supply, evaluate warehouse range for the whole
object using its original designated bounding box. Let Co be the object's geometric center,
Cw the warehouse's stable geometric center, and w, l, h the object's full width, length,
and depth/height in metres. Define:

```text
object_radius = sqrt(w*w + l*l + h*h) / 2
supply_distance = max(0, euclidean_distance(Cw, Co) - object_radius)
eligible_by_range = supply_distance <= 100 metres
```

Use the whole physical box dimensions, including every designated block. Compute centers
in locally unwrapped X coordinates and use the shortest wrapped X displacement in the
distance. In storage coordinates a unit cell c occupies [c,c+1] and its center is c+0.5.
The quarry center is `min + size/2`. The warehouse center is the geometric center of its
registered w×h×6 storage envelope, excluding the halo: the footprint midpoint and base Z
plus 3 metres. It does not move with stock rearrangement, filling order, or active capacity.
Clamping a negative distance to zero does not change eligibility.

For workbenches, use the center of the middle plank as `Co` and half the diagonal of
the 5×2×4 envelope as `object_radius` in both directions. Rank eligible warehouses from
the relevant buffer. Travel time uses the warehouse handover cell and the base-level
aisle cell directly in front of the corresponding workbench pallet.
[Workbench specification](../specs/features/workbenches.md)

For direct workbench deliveries, use the middle plank center of the sender and a
50 m base range. For two benches, use the 3D Euclidean distance between middle
plank centers. For a construction site, subtract half the diagonal of the original
rotated blueprint box from the center distance. Apply the same wrapped X geometry
and use the actual handover or target cells to calculate travel.
[Direct delivery geometry](../specs/features/direct-workbench-deliveries.md#reach-and-travel)

Spatial eligibility is the same for every cell of a quarry or construction site. Do not
shrink or move the reference box as extraction or construction proceeds, and do not repeat
this range test from each work cell. Demand, material, stock, capacity, lifecycle, and other
start prerequisites still apply independently.

The agreed reference for selecting the nearest eligible warehouse is the actual work cell.
The whole-object range test defines a shared spatial candidate set, not one warehouse
ordering for every cell. Reuse that candidate geometry across tasks; warehouse registration,
removal, or geometry changes can affect it, while ordinary stock changes affect current
admission eligibility. A temporarily full warehouse must remain discoverable when demand
returns.

A baseline nearest search can filter current prerequisites and take the minimum squared
wrapped distance from the work cell in one pass, without sorting all candidates or taking
a square root per comparison. The implemented quarry selector uses the cell center to
warehouse center distance, breaking ties by warehouse registration ID, then lifetime.
Its disposable per-quarry cache chooses a cold traversal of nearby warehouse claim chunks
or warehouse records using chunk count and retained hash-table capacity as a cost heuristic.
An empty registry skips both traversals; a large enclosing sphere in a sparse world avoids
millions of empty chunk probes. Cold counters distinguish chunk probes, scanned table
buckets (including holes left by removals), and live records. Registration, removal, or a claims rebuild
invalidates geometry; stock, material, Stop/Enable, incoming promises, and active-capacity
changes only filter the retained candidates. Reopen rebuilds this unsaved cache on demand.
The expected working case is that the sphere of radius
`object_radius + 100 metres` yields a candidate list small enough for this local scan.
Validate that expectation under **SIM-03** by measuring candidate counts and lookup cost
against task-start rates, object sizes, and warehouse density. More elaborate indexes or
a reusable center-based ordering may accelerate lookup while preserving the block-relative
selection rule.

Construction charges this complete nearest-source pass, including cold discovery, to its
admission visit allowance. A lookup completes atomically and can exceed the remaining
allowance; the scheduler then yields before another lookup. Separate selector counters
include every retained candidate, chunk reference, chunk probe, live record, and the
conservative retained-bucket cost of a table traversal. The
[optimized measurements](validation/construction-authority.md#nearest-construction-supply-lookup-2026-12-08)
cover normal and 4,096-source cold/warm cases, including multi-chunk warehouse footprints.
This bounds how lookups compose within a turn; a single lookup has no hard wall-time bound.

This is an intentional enclosing-sphere approximation, not the exact distance to the box
or a maximum journey length. It can include warehouses more than 100 metres from the actual
surface of an elongated object. A permitted warehouse serves the entire object even when
some individual work cells are farther away.

Actual transport time and food cost use the specific extracted block or construction
placement cell and the warehouse's transport endpoint under the agreed displacement
formulas. Do not use the adjusted supply distance or the object's center to shorten a
task's journey. Accepted schedules retain the existing fixed-plan rules.

The object radius can be computed once. Candidate eligibility can use squared center
distance against `(100 + object_radius)^2`, avoiding a square root for every candidate.
The [isolated selector](../src/voxel_app/quarry_supply.zig) preserves exact half-cell
centers and the inclusive boundary with integer arithmetic. It reads real registered
sources and warehouses, reserves nothing, and starts no jobs; acceptance must recheck the
source, layer, lifecycle, demand, and capacity together with the durable job transition.
Remaining supply-range policies belong to **SIM-17** and **WH-03**.

## Warehouse roles and balancing

The implemented warehouse roles govern inter-warehouse deliveries. All roles accept
eligible goods from extraction and production and supply production and construction;
their differences concern warehouse-to-warehouse transfers:

| Role | Receives from other warehouses | Sends to other warehouses |
| --- | --- | --- |
| Requesting | Normal and providing, with no role-based preference between those sources | None, including other requesting warehouses |
| Normal | Normal and providing, preferring providing sources | Normal and requesting, preferring requesting destinations |
| Providing | None | Normal and requesting, preferring requesting destinations |

The [warehouse balancing specification](../specs/features/warehouse-balancing.md) defines
first-version deliveries without roads: permitted pairs must be within 5,000 metres
between their centers. Choose the source/destination side-halo cell pair with minimum
agreed haul time, breaking ties by its canonical wrapped (source X,Y,Z, destination X,Y,Z)
tuple. Terrain, endpoint floors and walking connectivity do not gate admission. Only
balancing between normal warehouses uses neighbors; other permitted roles can trade
directly. A normal warehouse may supply a requesting warehouse,
production, or construction below its own target. The target drives replenishment, not a
protected reserve. Later road-based logistics and [Retire](#future-warehouse-retire-mode)
are separate decisions.

For a normal pair A–C, any enabled normal warehouse B of the same material with positive
active capacity suppresses the direct link if both legs are shorter than A–C and their sum
is at most 1.25 times A–C. Current stock does not change the geometry. A normal warehouse
with no active pallets can send its remaining stock, but cannot receive balancing cargo
or serve as the reason to suppress a link between two others. A chain of neighbors does
not forward a remote order: a lone block may remain at its source.

Balance projected stock (present plus accepted incoming) as a fraction of target. Start
above a 10 percentage point difference and stop at or below 5 points; these are the initial
tuning values. A whole block must reduce the difference. Moving a block from 4/3 to 3/4
between equal targets is therefore unnecessary. These thresholds govern new normal-to-normal
balancing work only; one missing block can still trigger quarry replenishment. Retain and
save each pair's active direction even between flights; restore it rather than inferring
it from cargo in transit. New pairs default to idle. Endpoint role, material, enabled-state
or active-count changes, and loss of the eligible neighbor link, reset the pair to idle
under the spec's hysteresis contract. [Allocation applies to known, ready contenders](../specs/features/warehouse-balancing.md#clarifications).
At a scarce source, construction sites and requesting warehouses take turns by object
across restocks. The implementation reuses retained source links with a bounded cursor;
the construction-first fallback was not needed. This cursor restarts on reopen, while
accepted cargo, reservations and schedules are durable.
For the last missing block at a normal warehouse, choose a ready quarry over a ready
provider only when extraction plus haul delivers the block more than 30 simulation
seconds earlier; exactly 30 seconds of savings keeps the provider. Directed replenishment
stops once stock plus accepted incoming reaches the receiver's target. When a normal
warehouse with zero active pallets balances with
normal neighbors, choose the lowest projected fill fraction, then the nearest center.

Each inter-warehouse trip carries one block. Players choose the material and role in the
same creation dialog, with Normal preselected. They may change the role of an operating
warehouse for new assignments. Accepted shipments finish in both directions. Clients fit
loading and unloading into the accepted travel time, holding each endpoint for
`min(100 ms, trip duration / 4)` and interpolating through the remaining interval.
These holds only affect presentation. A shared halo cell can be both endpoints: handover
is then due at acceptance's simulation time with the ordinary reservation and exactly-once
accounting, no minimum
duration, flight or mandatory gestures. All destinations share the sending warehouse's [dispatch interval](../specs/features/warehouse-balancing.md#dispatch-interval).
The minimum interval is 1,000 simulation milliseconds for every source and all its
destinations, including a normal warehouse sending remaining stock after the player
disables its last pallet. Idle time earns no extra departures. Stop/Enable, role and pallet
edits, and save/reopen preserve the deadline. Accepted work completes without an observer;
middle-only clients reconstruct its position from the shared regional cargo stream.
The [validation record](validation/warehouse-balancing.md) maps the feature's tests and
component measurements. The 100,000-job target is worldwide concurrent work, with only
the locally observed subset prepared for rendering.

## Automated extraction and delivery to storage

Mining one block in a designated zone and hauling its yield to the nearest eligible warehouse form one task. Select the destination before mining begins. At acceptance the warehouse must accept the yielded material, have room for it, and allow new work under its lifecycle rules. First-version quarry transport uses the terrain-independent transport policy below without terrain-reachability checks. Reserve that capacity and pay the operating cost of both phases at task start. If no eligible destination is available, the block stays in place and work waits. The task finishes when the warehouse receives the cargo against its reservation.

New quarry work requires replenishment demand at its destination. Use the [warehouse Q2 deficit](../specs/features/warehouses.md#q2--what-does-active-capacity-restrict), `max(0, 4A - C - I)`, where A is the number of active pallet columns, C is stored stock, and I is accepted incoming quantity. A quarry task contributes to I from acceptance, including its extraction phase. Once stored stock plus accepted incoming goods reaches the target, do not start further extraction for that warehouse, even if buffer capacity remains. Already accepted extraction and delivery finish normally.

Resume demand processing in response to relevant changes. Stock removal, warehouse creation or enabling, and target increases can create or reopen demand. A deficit of one block is sufficient; the first version has no additional lower-stock threshold for restarting extraction. Processing may briefly defer and combine repeated notifications, using current demand when handled. Consider eligible quarries with available blocks, free extraction places, and the other start prerequisites. Each accepted start coherently increases incoming quantity and reduces the remaining deficit, so competing starts cannot all consume the same demand. Arrival of an already reserved delivery transfers its quantity from I to C and does not itself change the deficit.

Unmet demand remains pending when no task can start. Reconsider affected work when a relevant prerequisite changes, such as an extraction place becoming free or food becoming available. Find affected work without continuously polling unchanged warehouses or scanning all warehouses and quarries. These rules partially resolve **SIM-12** and **WH-03**; concrete queues and indexes, notification reliability, processing budgets, and allocation among competing suppliers remain open.

For the first version, filter warehouses by the [whole-quarry supply reach](#supply-reach-and-actual-haul-distance), then select the nearest otherwise eligible warehouse by straight-line distance from the extraction site, taking wrapped X into account. Transport ignores surrounding terrain and uses axis-aligned movement without diagonal segments: couriers may pass through walls and cross unsupported space. Do not search for a traversable route or require a walking path into or out of the quarry, an exit ramp, or a walkable warehouse endpoint. Demand, capacity, payment, lifecycle, structural safety, and extraction-order rules still apply. Both phases retain their accepted simulation-time schedule and cost under the timing rules below.

Add terrain-aware route search in a later iteration. Early versions of that routing will likely allow flying couriers to reach places inaccessible under current player movement rules; this is a direction to explore, not a selected flight or traversal model. Define those movement rules and reconsider destination search when routing enters scope. Clients may adapt presentation independently, without making successful extraction or delivery depend on a visually traversable path.

The first automated mining method is a quarry. Only fully extractable zones are admitted, and all admitted quarries use simplified top-down layer mining over their full depth. Horizontal tunnel mining will be a separate method with access from a reachable vertical face.

A quarry may run at most `max(1, round(x * y / 5))` extraction phases concurrently, where `x` and `y` are its designated width and length in blocks and rounding is to the nearest integer. Its depth does not affect this limit. A 5-by-5 quarry allows five simultaneous extractions and a 10-by-10 quarry allows twenty. Each started extraction occupies one place until its extraction phase ends in simulation time. Removing the physical block at task start retains that occupied place through the phase. Once extraction finishes, another eligible extraction may start while the same task's NPC carries its yield to the warehouse. The delivery retains its cargo, capacity reservation, and obligations until handover.

For layer-by-layer mining, a free extraction place may begin work in the next layer as soon as the current layer is physically empty, even while extraction phases in the upper layer are still running. Layer ordering follows physical block removal at task start. The quarry's concurrency limit applies to all running extraction phases across all layers; moving to a lower layer does not free places occupied by unfinished upper-layer extractions.

Lack of demand can hold up this layer transition. If the remaining upper-layer blocks have no eligible destination with demand, leave them in place even when materials below are in demand. For example, a quarry waits for demand for its remaining upper-layer stone before reaching the ore underneath. Other eligible work in the current layer may continue; lack of demand does not authorize bypassing the layer order or extracting surplus merely to expose deeper material.

For automated v1, the [strict quarry admission contract](../specs/features/resource-extraction-zones.md#planned-quarry-support-rules) accepts a zone only when its entire volume can be extracted. Before committing registration, verify affected existing constructions and accepted blueprint targets in the completed logical world with the quarry empty. Also establish safety of all intermediate states allowed by top-down layer removal, including still-existing constructed cells inside the zone. An impossible or inconclusive full-extraction proof rejects the selection or defers validation; it never admits a partial quarry. Immutable cells and other contents without a supported automatic removal outcome cannot be left behind as exceptions.

From successful designation onward, no construction outside the quarry may use any of its cells for support. New placements, accepted blueprints, and later outside changes must use a support view where all designated quarry volumes are air. New quarry admission must preserve earlier quarries' guarantees, including safe interleavings and still-existing internal constructions. Physical blocks remain available for movement, targeting, and rendering until extracted; generated terrain remains exempt from construction validation.

**Internal admission and later maintenance:** a quarry may contain a construction supported from outside its bounds, such as a pallet on stone immediately beneath the quarry floor. Admission checks candidate and affected earlier internal roots with their own same-layer peers and upper cells masked, their own lower cells retained, and every other quarry empty. For an earlier root, the new candidate is also empty. A new quarry over that pallet's stone floor is refused until the pallet is mined; an independent route is allowed where ordinary rules permit it. Later destructive block edits now preserve the same root-specific proof before commit. Present same-layer peers or another quarry's contents cannot hide loss of the final independent route. Once the dependent is mined, its former support loses this obligation.

This strict decision supersedes the earlier safe-upper-prefix, first-excluded-level, and ordinary-check fallback rules. Every admitted quarry uses simplified mining throughout. Registration must carry the structural work so ordinary task starts do not repeat outside support searches. A missing destination, warehouse demand, capacity, or food may still pause work; admission guarantees extraction capability and structural safety, not immediate economic readiness.

Later mutations, including manual mining, must preserve the admission guarantee and its extraction-order assumptions before they commit. If a proposed change cannot be shown safe, reject or defer it. Do not commit a change that breaks the guarantee and then fall back to ordinary checks. Destructive block-edit maintenance and certified manual top-layer extraction are implemented. The current save format retains format 10's guarantee and rejects older worlds through the normal version error; old-save migration, recertification, and a legacy manual mode are absent. Current-format save/reopen preserves the quarry frontier and coherent manual outcomes. The durable extraction/haul authority transition, recovery and automatic matching are implemented; [regional task publication](validation/regional-quarry-jobs.md) completes T7.

**Manual mining in certified quarries:** players may mine below the current automatic layer when a separate pre-commit check proves both the immediate edit and safety of the remaining permitted extraction orders. The authoritative below-layer path performs this check alongside ordinary destruction. A source in the highest occupied layer uses the admission guarantee without per-block outside searches. A harmless lower-layer hole is allowed; one that would strand a surviving internal root after a future peer removal is refused. Automatic extraction will stay top-down.

The current runtime screens every nonair physical block in a new zone for an ordinary mining yield accepted as warehouse cargo and a shared NPC duration. Leaves, water, and immutable deeprock prevent admission of the whole box, independent of current warehouses or demand. It checks AC26's final-empty external condition and internal intermediate states for the candidate and affected earlier quarries before ownership transfer. Both use the ordinary validator and completed outside world. Indexed discovery resolves cold persisted metadata and uses per-chunk zone constructed indexes within the reverse support envelope; dependency chunks, root passes, and support reads share command-wide ceilings across internal checks, external comparisons, and retries. A known all-air candidate skips structural work, and natural-only sources add no candidate internal roots. Actual support loss is distinguished from inconclusive checks, resource exhaustion, and retryable data failures. See the [external admission contract and limits](../specs/features/resource-extraction-zones.md#implemented-external-support-admission) and [internal proof](../specs/features/resource-extraction-zones.md#implemented-internal-support-admission).

New ordinary outside placements, including new pallets, now use the shared validator with every designated quarry volume as air for support. Player, observer, and service entry points and client prediction apply this rule together with ordinary alternative-support routes. Physical occupancy, collision, targeting, rendering, road composition, and cargo accounting keep their physical view. Support reads use local chunk claim indexes within the existing 28-cell window. Missing near discovery or support data cannot confirm a placement; relevant claim/source changes refresh stationary previews, and authority rejection restores the predicted cell and carried item.

New warehouse registrations also require every existing member pallet's floor to be outside all quarry claims. Blueprint applications mask quarry-owned foundations, with immutable-floor overlaps excluded from supported saves, and fulfillment uses the same virtual-air view in its bounded below/four-XY support probes. Physical occupancy, target identity, inventory, and warehouse restoration keep their existing checks. These rules are implemented for authority and client paths.

Outside destructive edits now retain the ordinary physical proof and add a completed-world check with every quarry as air. Removing the final independent support route is refused; another real non-quarry route permits removal. A root known to be unsupported before the edit remains an existing legacy defect, while missing or clipped evidence cannot prove that exception. Physical checks still protect surviving internal constructed roots. The extra check retains the existing edit/root support windows and uses local claim indexes, with no all-zone scan. See the [outside-removal contract and validation](../specs/features/resource-extraction-zones.md#implemented-support-for-outside-destructive-edits).

Destructive edits also maintain internal roots using existing constructed indexes and the same root mask as admission. Only below-layer edits can change a surviving root's retained own-quarry support; another quarry already masks the edit, and same-layer or lower roots already exclude it. Ordinary top-down mining therefore adds no internal support searches, while outside removals check only affected local roots. Every added proof keeps the ordinary edit/root support windows and a bounded cache. Unknown owner bounds or support data defer, and clipped or incomplete failed proofs refuse before terrain or inventory changes. Dirt/grass transitions and road slope metadata preserve structural semantics. See the [removal-order proof and validation](validation/quarry-removal-orders.md).

Current-format saves restore without reapplying structural admission. Decoding validates current fields, supported outcomes, unique ownership, terrain holes, and immutable-floor exclusion, then rebuilds the authoritative occupied-layer index. Every quarry admitted by the checked writer paths carries the guarantee implicitly; no saved certificate bit is needed. Top-layer manual removal skips dependent enumeration, the external structural preload, and support searches while retaining source/owner/immutable/inventory checks and atomic road/soil/publication effects. Below-layer and outside edits preserve the remaining orders. Clients with partial zone snapshots may predict a known source optimistically and reconcile authority refusal; missing distant support cannot prevent submission of a valid top removal. Automatic matching now uses this same certified authority path. [Entry points and validation](validation/certified-quarry-extraction.md)

Starting a task removes the source block. Acceptance checks the current source identity and ownership, supported outcome, allowed layer, and admission guarantee alongside payment and the destination reservation. On success the source cell immediately becomes protected air in the zone, supplies no support, and cannot yield a second block.

The first cargo visualization leaves the extracted cell visibly empty from acceptance.
The flying cube appears once the simulation confirms hauling and uses the mining yield,
such as crushed stone for natural stone. A future NPC animation could show the same
worker mining and carrying the yield. Any temporary mining model or local collision
would belong to that future presentation. Support checks and extraction eligibility
always read the authoritative world.

### Extraction duration, travel, and food

Each material has an extraction-speed modifier. Use the source block's material, before conversion to its mining yield. NPC extraction takes three times as long as player extraction of that material. Delivery duration is independent of the carried material.

The [material extension and initial timing table](../specs/features/resource-extraction-zones.md#material-yields-and-extraction-duration)
set `player_seconds = 3 / speed_modifier` and `npc_seconds = 3 * player_seconds`.
Manual mining of metal ore, limestone, clay, and coal yields one block of the source type.
The inventory, matching warehouse stock/cargo, manual transfers, and persistence support
these items. Their player durations are 6, 4.5, 1.5, and 3 seconds respectively, and the
shared NPC durations are three times those values. Automatic quarry jobs use these same durations.

**Raw placement clarified 2026-12-01:** all four items may be placed in one second and
retain the same structural behavior as before mining. Their actual block type, appearance,
mining yield, and extraction duration remain the raw material. Ore, limestone, and coal
keep their natural-rock foundation semantics; clay keeps its soil-platform support without
grass timers. Blueprint capture still excludes the four raw
types. This supplies a way to empty the player's slot without a warehouse and does not
change automatic extraction. Quarry structural certification was introduced in format 10 and remains active.

For first-version quarry deliveries, let dx be the shortest signed displacement along wrapped X, dy the signed Y displacement, and dz the destination height minus the extraction height, all measured in block units. Travel duration in simulation seconds is:

```text
travel_seconds = (abs(dx) + abs(dy) + 2 * abs(dz)) * 0.5
```

A horizontal block takes 0.5 seconds; a vertical block takes 1 second in either direction. Future NPC transport animations move along one axis at a time, with no diagonal motion. The precise axis order remains open. After selecting the warehouse by center distance, choose the existing base-level side-halo candidate with minimum transport time, breaking equal-time ties by canonical (X,Y,Z) lexicographic order. Source and endpoint positions use their unit-cell centers; their displacement is therefore an integer number of blocks. Equal half-world X alternatives choose positive X. Terrain does not introduce detours or block transport in this version.

Every automatic trip uses the directional tariff below.

```text
travel_food = 2 * (abs(dx) + abs(dy)) + 10 * max(dz, 0) + 4 * max(-dz, 0)
```

For dx=3, dy=4, and dz=2, travel takes 5.5 seconds and costs 34 food units.
With dz=-2, it takes the same time and costs 22 units.

The shared [haul calculation](../src/voxel_app/quarry_supply.zig) returns exact integer
milliseconds (`500 * (abs(dx) + abs(dy) + 2*abs(dz))`) and integer food units. Endpoint
selection uses this calculation. Acceptance adds 30 for extraction or 20 for
installation and charges the combined amount once. For food shipments it checks the
edible arrival, projected fill, reservation room and the receiver's share of payment.
Handover settles food in transit and stored food separately through the scheduled
arrival boundary before merging. [Food freight rules](../specs/features/food.md#deliveries)

## Production and outbound delivery are separate jobs

Delivering a finished block from a workbench is a separate task from producing it.
Once products enter the output buffer, a courier can take one block to another
workbench, a construction site or a warehouse that needs it. At departure, debit
the food and take the block into the job's custody.

In the first version, calculate travel duration when the delivery starts and do not recheck or replan its route afterward. Its accepted food cost and travel duration are not recalculated in response to world changes along the route. This is a deliberate performance simplification. The fixed duration is measured in simulation time; coordinated slowdown under overload changes how quickly that time advances in real time.

Visualization may adjust the NPC's motion to fit current terrain, for example to avoid walking through the air after terrain changes. This is purely visual and must not feed changes back into simulation state, travel timing, food costs, or delivery outcomes. It does not introduce simulation route checks, including when the NPC is observed by several players.

The [travel policy](game-vision.md#responding-to-world-changes-during-travel) applies this simplification to active deliveries; updated routing information serves new deliveries. Stopping a destination preserves already accepted deliveries, and ordinary player dismantling cannot remove it while those obligations remain. Player cancellation of accepted work is outside the first version. Exceptional failures still need cargo and task outcomes under SIM-16; they do not introduce route checks in the first version.

## NPC movement does not create congestion

In the first version, NPCs do not collide with or block one another in the simulation. Opposing couriers on a narrow bridge and crowds near a warehouse do not create traffic queues or change travel duration or food costs. Terrain and road properties belong to the later route-aware model; first-version quarry transport follows the terrain-independent, axis-aligned policy above.

Movement separation will likely be added as a visual effect to reduce overlap between displayed NPCs. It must not change authoritative routes, progress, arrival times, resource costs, or work outcomes. No visual avoidance algorithm is selected, and the simulation must behave identically without this visual effect or when different players observe the activity.

## Architecture ideas to revisit later

Warehouse Q22 selects a shared executor for the first warehouse implementation. Broader
simulation execution and scaling remain open; retained alternatives include:

- World-data service and simulation on the same thread.
- A separate world-data service and a simulation event loop acting as an orchestrator for workers. One variant isolates workers behind inbox communication with the orchestrator; another allows workers to access the world-data service themselves.
- A separate world-data service and simulation worker threads without an orchestrator.
- Another approach if it better serves the requirements.

One possible structural simplification is to ensure that only one simulation worker can modify a particular chunk at a time, reducing synchronization with other simulation workers and ideally with the world-data service. The [ownership principles](#state-ownership-and-publication) accept exclusive access for batches as a design direction; using chunks as the unit remains exploratory. No partitioning, worker topology, or cross-chunk coordination scheme has been selected.

### Direct mutation of distant chunks

Another candidate is to let a simulation thread update world-data service data directly, avoiding asynchronous communication for each edit. The world-data service could grant an exclusive mutability lock on a chunk so the simulation thread can perform multiple edits without per-edit coordination while holding it. In this proposal, such access is allowed only for chunks sufficiently far from all current players.

This remains an architecture idea, not a selected mechanism. Acquiring and releasing exclusive access still requires coordination; distance alone does not establish safe exclusive access. The distance threshold, behavior when a player approaches, and interaction with other users of the world-data service remain open. The idea aims to reduce coordination cost without prescribing how ownership or publication works.

## Whole-world operation and visible overload

Simulation must support active work across the entire world, including distant areas. The quarry prototype now has bounded scheduling and common-clock slowdown; policies for the wider economy remain to be designed. They must preserve the [principles for time, observation, and overload](../DESIGN_PRINCIPLES.md#budget-memory-and-define-overload-behavior), including coordinated slowdown under sustained overload.

Persistent capacity shortages use the [global overload feedback](#global-overload-feedback), including measured simulation speed and an unobtrusive warning. The first prototype selects concrete thresholds, averaging and passive HUD layout; reference-hardware and mixed-economy acceptance remain open.
