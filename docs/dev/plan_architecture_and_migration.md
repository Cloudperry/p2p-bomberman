# Architecture Overview & Lockstep Migration Plan

This document describes the current prototype architecture, summarizes its main limitations, and outlines a migration path toward **buffered deterministic lockstep (>=30 Hz) with interpolated rendering**—plus **rollback netcode** as an optional stretch goal.

---

## 1. Current System Overview

The prototype implements a minimal peer-to-peer Bomberman base split into two executables:

- **Matchmaker (`src/Matchmaker.nim`):** A single-process server built on `treeform/netty` (reliable UDP) using `flatty`-serialized messages (`src/ClientServerProtocol.nim`). It queues players, records each client's NAT-mapped UDP endpoint, forms lobbies of configurable size (`--lobbySize`, default `2`), triggers NAT hole punching, collects self-reported average handshake RTTs, assigns the initial leader and succession list, and hands off `csStartGame`.
- **Game Client (`src/Game.nim`):** A single-file client mixing Raylib rendering, `netty` matchmaking, raw `std/net` UDP peer networking (`src/PeerProtocol.nim`), and keyboard input (`src/Input.nim`). After matchmaking and UDP hole punching/handshaking complete, the client disconnects from the matchmaker and plays directly over a full P2P UDP mesh.

### Current Synchronization Model
- **Strict 0-buffer lockstep (`12.5 Hz` / `80 ms` tick):** Each client collects at most one discrete grid move per tick, broadcasts `pmInput` (with a state checksum), and refuses to start the next tick until all peers' inputs for the current tick arrive—or until a local `0.50 s` fallback timeout expires.
- **Direct grid rendering:** Raylib draws player squares directly at their discrete integer `gridPos` with no animation or interpolation between ticks.
- **Ad-hoc state correction:** When the leader observes a checksum mismatch on an incoming `pmInput`, it broadcasts `pmSyncState` to overwrite peers' player positions and tick counter.

---

## 2. Current Limitations & Shortcomings

### Transport & Matchmaking
- **Protocol mismatch with design plan:** Matchmaking uses `netty` (reliable UDP) instead of TCP.
- **Dual-socket NAT workaround:** Because the client opens both a `netty` matchmaking socket and a separate raw UDP `peerSock`, `PeerProtocol.nim` currently hand-crafts `netty` packet headers and filters `netty` control replies so `peerSock` can probe its NAT-mapped port on the matchmaker's UDP port.
- **Matchmaker robustness & scaling gaps:**
  - Head-of-line blocking in the queue stalls lobby formation behind any client whose UDP probe hasn't arrived yet.
  - Linear `O(N)` scans on queue lookups/removals and memory leaks (`probeConnIds` is never pruned; stalled lobbies remain in `connToLobby` when one peer drops during hole punching).
  - No hole-punch timeout, abort notification, or re-queue flow if a peer disconnects before `csStartGame`.

### Synchronization, Consistency & Game Feel
- **High-latency step-by-step stalls:** With no input buffering/pipelining, effective tick cadence degrades to `max(80 ms, slowest peer one-way latency)` and cannot smoothly sustain >=30 Hz over real networks.
- **Determinism & consistency bugs:**
  - Unilateral `0.50 s` per-tick fallback timeouts cause peers to diverge when packets arrive near the timeout boundary.
  - Single lost packets can stall or desync receivers once the sender advances past that tick.
  - Checksums are compared against the wrong tick boundary (pre-tick vs. post-tick), and `pmSyncState` lacks rate limiting, a leader term/epoch, and clean handling of peers ahead of the leader.
  - No start barrier ensures all peers begin tick `0` together.
- **Visual & gameplay gaps:** Discrete 1-tile snaps at 12.5 Hz look choppy on 60+ Hz displays, and Bomberman mechanics (bombs, explosions, destructible blocks, deaths/win state) are not implemented yet.

### Distributed Systems / Course Requirements
- **Consensus & fault tolerance are missing:** Peers never run the bully leader election (`leaderOrder` is unused), there is no heartbeat failure detection (`lastHeard` is written but never checked), and there is no 10 s grace/no-input/kick coordination or rejoin flow.
- **Deployment & observability gaps:**
  - The client always opens a Raylib GUI window, preventing execution on headless course VMs (`svm-11*`).
  - Logging is plain `echo` without timestamps, node IDs, file output, or gameplay/election events.
  - No runtime performance metrics (tick rate, input latency, resync count, bandwidth) are recorded.
  - `Game.nim` mixes all subsystems in one ~670-line file, making modularity and report-to-code mapping harder.

---

## 3. Migration Plan: Buffered Deterministic Lockstep with Interpolated Rendering

The goal is a clean separation between transport, deterministic `>=30 Hz` simulation, distributed coordination, and high-refresh rendering.

### Step 1: Switch Matchmaking to TCP & Modularize the Codebase
- **TCP matchmaking + raw UDP probe:** Replace `netty` with length-prefixed TCP (`std/net` or `std/asyncnet`) for matchmaking (`cs*` messages), paired with a lightweight raw-UDP NAT probe listener on the matchmaker (same port number, UDP). Remove all `netty` dependencies and manual `netty` packet framing from `PeerProtocol.nim`.
- **Fix matchmaker lifecycle & scaling:** Separate "probing" clients from the ready queue, key probes by token in a hash table, use a queue structure with `O(1)` pops, and add hole-punch timeouts so incomplete lobbies clean up and re-queue surviving players.
- **Split `Game.nim` & support headless nodes:** Separate matchmaking client, P2P session/NAT, lockstep/consensus, game simulation, and Raylib rendering into distinct modules. Add a `--headless` / bot mode and structured logging (`std/logging` or `chronicles`) so 3–5+ nodes can run and be demonstrated on the `svm-11*` VMs.

### Step 2: Move Simulation to Deterministic Fixed-Point at >=30 Hz
- **30 Hz fixed timestep:** Run simulation at `30 Hz` (`~33.33 ms` per tick) using monotonic time (`std/monotimes`) rather than wall-clock `epochTime()`.
- **Integer-only game state:** Replace 1-tile jumps with `int32` sub-tile fixed-point coordinates (and integer timers for bombs/explosions) so movement feels smooth at 30 Hz and simulation remains bit-identical across machines.
- **Deterministic checksums:** Compute state checksums over canonical fixed-width state fields using a stable hash (e.g., `flatty/hashy2` or CRC32).

### Step 3: Add Input Buffering & Redundant UDP Delivery
- **Input delay window (`inputDelay`):** Pre-fill ticks `0 ..< inputDelay` (e.g. `2–3` ticks, ~67–100 ms at 30 Hz) with empty inputs. On tick `T`, sample local input for `T + inputDelay`, broadcast it, and simulate tick `T` from the already-buffered inputs.
- **Compact redundant input packets:** Encode each tick's Bomberman input as a compact bitmask (direction + bomb action) and attach the last `k` (e.g. `6–8`) ticks of local inputs in every `pmInput` datagram. Isolated UDP packet loss is absorbed automatically without retransmissions or stalls.
- **Strict wait on missing inputs:** Remove unilateral local fallback timeouts. If a required peer input for `simTick` is absent, pause advancing `simTick` until it arrives or the leader issues an agreed absence/kick decision.

### Step 4: Adaptive Clock Pacing & Interpolated Rendering
- **Clock pacing from buffer depth:** Track how many future ticks are buffered from each peer (`peerLatestTick - simTick`). When a peer's buffer lead runs low (or local clock drifts ahead), slightly stretch the local tick interval (e.g., `+5%` to `+15%`); when buffers are overly deep, slightly compress it to drain excess latency.
- **Render interpolation (`prevState` -> `currState`):** Retain the previous tick's entity state alongside the current tick's state. Render at the monitor's refresh rate using `alpha = clamp(tickAccum / currentTickDt, 0.0, 1.0)` to interpolate positions (`lerp`), keeping motion smooth even when tick pacing adapts or briefly pauses.

### Step 5: Complete Distributed Systems Features & Instrumentation
- **Failure detection & 10 s grace consensus:** Monitor `lastHeard` per peer; when a peer stalls, have the leader broadcast explicit agreed no-input / grace-window updates (so the other players do not freeze for 10 seconds) followed by a kick decision if the peer does not recover.
- **Bully leader election & fenced resync:** Assign IDs aligned with the connection-quality ranking and implement `Election` / `OK` / `Coordinator` messages with a monotonic leader term/epoch. Attach `(leaderId, term, syncTick)` to `pmSyncState` and rate-limit broadcasts.
- **Metrics:** Record RTT, effective tick rate, stall count/duration, input-to-apply delay, resyncs, and packet/byte throughput for the final report evaluation.

---

## 4. Stretch Goal: Deterministic Lockstep with Rollback

> **Scope note:** Rollback netcode is strictly a **stretch goal**. Only attempt it if the buffered deterministic lockstep system, interpolated rendering, leader election, fault tolerance, and VM benchmarks are already complete and working reliably—course grading focuses on distributed systems correctness rather than advanced game netcode.

### Why Migration Prepares for Rollback
Completing Section 3 builds most of the foundation rollback requires:
- A deterministic, integer-only simulation step decoupled from rendering
- Tick-indexed input ring buffers with multi-tick redundancy per UDP packet
- State snapshot structures (`prevState` / `currState`) and checksum verification

### Additional Work Required if Pursued
1. **Snapshot ring buffer:** Store full deterministic `GameState` snapshots for the last ~30–60 ticks (`1–2 s` at 30 Hz).
2. **Input prediction instead of stalling:** When a peer's input for `simTick` has not arrived, predict it (typically repeating that peer's last known input) and advance `simTick` immediately—eliminating input-delay stalls for the local player.
3. **Misprediction detection & re-simulation:** When late inputs arrive and differ from what was predicted at tick `T_mis`, restore the saved snapshot at `T_mis`, overwrite the predicted input with the authoritative input, and fast-forward `stepTick()` up to the current `simTick` (updating snapshots along the way).
4. **Rollback safeguards:** Keep sound/particle triggers idempotent or confirmed-tick-only so explosions/deaths don't double-trigger during re-simulation, and cap maximum rollback depth (e.g., `10–15` ticks) before pausing or falling back to leader resync.
