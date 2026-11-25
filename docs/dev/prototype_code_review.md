# Code review: P2P Bomberman AI prototype

Updated at commit `5e4ff1b` (~1.8k lines in `src/`, modularized). Both binaries (`matchmaker` and `distributed-systems`) compile cleanly and pass `nim check` with no errors. This review covers three things: the course requirements in `DSProject-description-2026.pdf`, the design plan (LaTeX), and implementation defects.

---

## 1. Course requirements: what's covered

| Requirement | Status | Notes |
|---|---|---|
| ≥3 nodes on separate machines, each with its own IP | ⚠️ Possible, not demonstrated | Full-mesh UDP works across hosts. Matchmaker supports bucketed queues for 2, 3, and 4 players ([MatchmakerProtocol.nim#L20-L21](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/MatchmakerProtocol.nim#L20-L21)), and the client has a UI slider for lobby size ([GameClient.nim#L179-L190](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L179-L190)). **However**, the client always opens a Raylib window ([GameClient.nim#L238-L260](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L238-L260)), so it **cannot run on the headless `svm-11*` VMs** until a headless mode is added. |
| Each node talks to ≥2 others | ✅ when lobby ≥ 3 | Peers form a full mesh, and the matchmaker talks to every client over TCP. |
| Nodes express state / readiness | 🟡 Partial | Setup readiness exists (`Handshake` ack, `PeerReady`). During matchmaking, clients can leave the queue via `LeaveQueue` ([GameNetworking.nim#L174-L190](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L174-L190)). Once gameplay starts, nodes do not send explicit "alive" / heartbeat, "leaving", or "leader" announcements. |
| Log all important events | ✅ Structured logging | Replaced `echo` with structured logging via `pkg/chronicles` across all modules. Logs include timestamps, log level (`INF`, `WRN`, `ERR`), topics (`topics="mm"`, `topics="nat"`, `topics="sync"`, `topics="net"`), and key-value fields. Gameplay events (checksum mismatches, `SyncState` applications, and tick fallback timeouts) and network validation errors are explicitly logged. Test scripts (`scripts/run_local_test.sh`, `scripts/run_local_test.ps1`) redirect each node's output into per-run files under `logs/run_YYYYMMDD_HHMMSS/`. |
| (a) Shared distributed state | ✅ Basic | Lockstep replicated state: `simTick`, player positions, per-tick input table, and checksum history ([GameSimulation.nim#L17-L20](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameSimulation.nim#L17-L20), [GameNetworking.nim#L64-L71](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L64-L71)). |
| (b) Synchronization & consistency | 🟡 Partial | Lockstep, checksums, and leader resync exist. The off-by-one checksum bug (C1) is resolved and stale tables are pruned on resync. Unilateral fallback timeouts (C4), single-loss desyncs (C5), and resync race conditions (C2, C3) remain (see §3). |
| (c) Consensus / leader election | ❌ Missing | The matchmaker picks the leader centrally. Peers never run an election. `leaderOrder` is received but never used ([GameNetworking.nim#L281](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L281)). |
| (d) Fault tolerance | ❌ Missing | No failure detector (`lastHeard` is recorded on packet arrival but never triggers timeouts or kick). No handling of a peer crash during hole punching or gameplay. No rejoin. |
| (e) Scalability (report only) | ❌ Not addressed | One single-threaded matchmaker. The O(n²) full mesh is fine for 4 players, but the report has to discuss sharding or regional matchmakers. |
| Performance evaluation | ❌ Missing | Handshake RTT is measured once during setup and reported to the matchmaker. Nothing continuously measures tick rate, input latency, resync count, or bandwidth. |
| Scaling demo (3 → 4 nodes) | ✅ Supported | Matchmaker supports 2–4 players with per-lobby queues. Corner spawns wrap cleanly across 4 quadrants ([GameSimulation.nim#L29-L35](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameSimulation.nim#L29-L35)), and `PlayerColors` has 4 entries ([GameClient.nim#L20-L25](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L20-L25)). Verified via `scripts/run_local_test.sh`. |
| Code readability / report↔code mapping | ✅ Modularized | Refactored into clean modules: `GameSimulation.nim` (pure deterministic rules), `GameNetworking.nim` (session/NAT/sync), `GameClient.nim` (input/rendering/UI), `MatchmakerProtocol.nim` (TCP framing & sum types), and `NetCommon.nim` (shared endpoints & monotonic time). |

> [!IMPORTANT]
> The prototype was built with AI assistance, so the AI usage section of the final report must document this, including prompts and workflow.

---

## 2. Design plan vs. implementation

| Design plan item | Status | Where / gap |
|---|---|---|
| 2–4 player lobbies | ✅ | Selectable via client ImGui slider (`2..4` players); matchmaker maintains separate queue buckets ([MatchmakerProtocol.nim#L20-L21](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/MatchmakerProtocol.nim#L20-L21), [GameClient.nim#L179-L190](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L179-L190)). |
| Find game / Match found / Start NAT hole punch | ✅ | Length-prefixed TCP messages `FindGame`, `MatchFound`, `StartHolePunch` using Nim 2.4 sum types ([MatchmakerProtocol.nim#L24-L44](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/MatchmakerProtocol.nim#L24-L44)). |
| Peer handshake (hole punching) | ✅ | Clean ICE-style candidate pairing: clients discover their public endpoint via UDP `NatProbeMsg` and send both public and local LAN endpoints in `FindGame`. Peers punch both candidates in parallel via `HolePunch` + `Handshake` and nominate the responding endpoint as `activeAddr` ([GameNetworking.nim#L73-L96](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L73-L96)). |
| Start game + connection-quality report | 🟡 | Clients report average handshake ping ([MatchmakerProtocol.nim#L39-L40](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/MatchmakerProtocol.nim#L39-L40)), not per-peer quality. Each RTT is a single sample. |
| Leave queue | ✅ | Implemented on both client and server. The client UI provides a "Leave queue" button while searching ([GameClient.nim#L208-L209](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L208-L209)), sending `LeaveQueue` over TCP and returning to `Idle`. |
| Matchmaker assigns player IDs from heuristic | ❌ | IDs are currently queue order `0..n-1` ([Matchmaker.nim#L112-L123](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L112-L123)). Ranking is a separate `leaderOrder` list. Bully election needs a single consistent priority. |
| Initial leader = best average ping | ✅ | [`computeLeaderOrder`](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L81-L86) sorts by `avgPingMs` ascending. |
| Matchmaker leaves after start | ✅ | Client closes TCP connection on `StartGame` ([GameNetworking.nim#L290-L291](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L290-L291)). |
| Matchmaking over TCP | ✅ | Uses length-prefixed non-blocking TCP (`std/net`). Netty has been removed. |
| Inputs + checksum, empty inputs as heartbeat | 🟡 | Broadcast every tick, but not used for failure detection. Checksums go to everyone, not just the leader. |
| Leader detects mismatch and sends sync state | 🟡 Partial | C1 checksum alignment bug is resolved. SyncState broadcast and follower application are functional, but edge cases remain (see C2, C3). |
| Disconnected player: 10 s grace, treated as no input, then kicked | ❌ | Unilateral **0.5 s per-tick fallback timeout** ([GameNetworking.nim#L448-L453](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L448-L453)) still exists instead of leader-coordinated grace/kick (C4). |
| Game freezes when leader disconnects; bully election | ❌ | Not implemented. |
| Clock sync | ❌ | Not implemented. Monotonic time (`monotonicNowSec()`) replaced wall-clock `epochTime()`, but Cristian's algorithm against the leader is not implemented. |
| Rejoin / add players mid-game | ❌ | Not implemented. |
| Bomberman gameplay | ❌ | Grid movement only. No bombs, destructible blocks, player deaths, or win conditions. |

---

## 3. Implementation issues

### Critical: consistency / correctness

**C1. [RESOLVED] Checksum comparison is off by one tick.**
- *Status:* **Fixed** in commit `25e88ae`.
- *Details:* `localChecksums[sim.simTick]` is now initialized at match start (tick 0) and stored after `stepTick` under the incremented `sim.simTick` ([GameNetworking.nim#L283](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L283), [L459](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L459)). This matches the pre-step state checksum that peers send in `PeerInput(tick: T)`. Checksum comparison on the leader now aligns with the exact simulation state before tick T was executed.

**C2. Resync can make a peer send two different inputs for the same tick.**
- *Status:* **Open**.
- *Details:* A `SyncState` reset sets `sentLocalTick = false` ([GameNetworking.nim#L388](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L388)). The peer can then send a *new* input for a tick it already broadcast. Peers that already simulated that tick used the old input, while others may overwrite it ([L352](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L352)), causing divergent simulation branches.

**C3. The resync protocol has edge cases and lacks fencing.**
- *Status:* **Partially addressed; core limitation documented**.
- *Improvements made:* Commit `6271205` added `pruneTicksBefore` to clean stale entries in `tickInputs`, `sentInputs`, and `localChecksums` on resync, refreshed `localChecksums[sim.simTick]`, and reset `tickAccum = 0.0` ([GameNetworking.nim#L383-L387](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L383-L387)).
- *Remaining gaps:*
  - When the leader and follower stay in lockstep, the leader's `PeerInput(T)` arrives before `SyncState(T)` and advances the follower to `T + 1`. The guard `syncedSim.simTick >= sim.simTick` (`T >= T + 1`) then rejects the resync ([GameNetworking.nim#L370-L377](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L370-L377)). A proper fix requires gating on a monotonic sync sequence / term allowing controlled rollbacks while rejecting reordered packets.
  - The leader broadcasts `SyncState` for every mismatching packet with no rate limiting.
  - `SyncState` lacks a leader term / epoch number to reject stale state from partitioned ex-leaders.

**C4. The per-tick fallback timeout breaks determinism.**
- *Status:* **Open**.
- *Details:* If a peer's input is missing for 0.5 s, each node advances independently with a zero input ([GameNetworking.nim#L448-L453](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L448-L453)). Late inputs are dropped ([L349](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L349)). Nodes that did receive the input apply it, causing state divergence. The "treat as no input" decision must be agreed via leader coordination. When a peer disconnects, the game also slows to ~2 ticks/s.

**C5. One lost packet causes a desync.**
- *Status:* **Open**.
- *Details:* Inputs for tick T are resent only while the *sender* is still on tick T ([GameNetworking.nim#L465-L472](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L465-L472)). Once sender A receives all inputs for T and advances to T+1, it stops sending tick T. If packet T from A to B was lost, B stalls until hitting the C4 fallback timeout. The standard fix is redundant input delivery (sending the last *k* inputs in every packet) or per-tick acks.

---

### High: fault tolerance / liveness

**F1. No failure detection.**
- *Status:* **Open**.
- *Details:* `PeerStatus.lastHeard` is updated on every valid inbound UDP packet ([GameNetworking.nim#L89](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L89)) but is never checked against a timeout threshold. Disconnected peers are never flagged or reported.

**F2. Leader election is missing.**
- *Status:* **Open**.
- *Details:* There are no Election, OK/Answer, or Coordinator messages, and `leaderOrder` is unused. If the initial leader disconnects, the session cannot elect a new leader.

**F3. A crash during hole punching leaves remaining peers stuck.**
- *Status:* **Open**.
- *Details:* If a client drops during `HolePunching`, the matchmaker cleans up its connection ([Matchmaker.nim#L272-L278](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L272-L278)) but does not notify surviving lobby members. The remaining clients wait indefinitely for `allPeersHandshaked` ([GameNetworking.nim#L411](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L411)). The lobby should be torn down with an abort notification and surviving players returned to queue.

**F4. No start barrier.**
- *Status:* **Open**.
- *Details:* Clients receive `StartGame` over TCP at slightly different times. An early client can enter `Playing` and advance ticks or hit the 0.5 s fallback before another peer finishes loading.

---

### Medium: protocol, NAT and design alignment

- **M1. [RESOLVED] Private IP rewriting replaced with ICE candidate pairing.**
  - *Status:* **Fixed** in commit `afc2f0c`.
  - *Details:* Replaced single-IP rewriting with dual candidate exchange (`PeerEndpoint.publicAddr` and `PeerEndpoint.localAddr`). Clients punch both public and local LAN endpoints concurrently, nominating the first responding address as `activeAddr` ([GameNetworking.nim#L73-L96](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L73-L96)).
- **M2. IDs and leader rank remain separate concepts.**
  - *Status:* **Open**.
  - *Details:* Player IDs are assigned by connection arrival index `0..n-1`, while `leaderOrder` is sorted by ping. The bully algorithm should establish a unified priority.
- **M3. Ping is a single RTT sample from the handshake.**
  - *Status:* **Open**.
  - *Details:* Handshake ping is measured once ([GameNetworking.nim#L345](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L345)) and includes up to one frame (~16 ms) of polling delay. Continuous RTT estimation is not implemented.
- **M4. [RESOLVED] Wall clock `epochTime()` replaced with monotonic clock.**
  - *Status:* **Fixed** in commit `6271205`.
  - *Details:* `monotonicNowSec()` (`std/monotimes`) in `NetCommon.nim` is now used for all timers, reconnection intervals, keepalives, and RTT calculations across `Matchmaker`, `GameNetworking`, and `GameClient`.
- **M5. `tickAccum` grows without bound while waiting for inputs.**
  - *Status:* **Open**.
  - *Details:* `tickAccum += dt` continues accumulating while stalled waiting for peer inputs ([GameNetworking.nim#L425](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameNetworking.nim#L425)). When inputs arrive, ticks burst rapidly. `tickAccum` should be clamped.
- **M6. [RESOLVED] Deserialization hardening & packet validation.**
  - *Status:* **Fixed / Mitigated** in commit `08ab52d`.
  - *Details:* Flatty dependency pinned with bounds/stack guards, `--define:flatty64` added to `config.nims`, and `decodeFlattyExact` implemented in `NetCommon.nim` to reject trailing bytes and log invalid/truncated packets.
- **M7. [RESOLVED] Matchmaker connection tracking and probe cleanup.**
  - *Status:* **Fixed** in commit `afc2f0c`.
  - *Details:* Migrated to TCP `clients: seq[TcpMatchConn]` with clean removal on disconnect (`clients.del(i)`). UDP probes are handled via dedicated `probeSock` and stale probes are pruned periodically via `prunePendingProbes`.
- **M8. [RESOLVED] Re-queueing client duplicate prevention.**
  - *Status:* **Fixed** in commit `184785f`.
  - *Details:* `queues.removeFromQueues(conn.id)` is always called before adding a player to a lobby queue bucket ([Matchmaker.nim#L179](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L179)).

---

### Low: code quality

- **Modularization [RESOLVED]:** `src/Game.nim` was decomposed into `GameSimulation.nim`, `GameNetworking.nim`, `GameClient.nim`, `MatchmakerProtocol.nim`, and `NetCommon.nim`.
- **Client Leave Queue [RESOLVED]:** Implemented in `GameNetworking.leaveQueue` and exposed via ImGui button in `GameClient.nim`.
- **Integer wire width [RESOLVED]:** `--define:flatty64` in `config.nims` enforces consistent 64-bit wire width for flatty integers.
- **Sorting [RESOLVED]:** Replaced hand-rolled sorting with `std/algorithm.sorted` and `std/sequtils` in `Matchmaker.nim` and `GameSimulation.nim`.
- **Input edge-triggering:** Input uses `isKeyPressed` ([GameClient.nim#L113](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/GameClient.nim#L113)), so holding a key does not produce continuous movement. Buffered/pacing input will address this.
- **Dead code:** `Input.nim` still contains unused recording/playback routines that can be trimmed.

---

## 4. Remaining work, roughly by grading weight

1. **Headless / bot client mode (`--headless`):** Run without Raylib window initialization so 3+ nodes can run and be benchmarked on headless `svm-11*` VMs.
2. **Lockstep consistency & redundancy (C2, C4, C5):**
   - Redundant input window (attach last *k* ticks to every packet) to absorb single-packet losses without stalls.
   - Replace unilateral `0.5 s` fallback timeout with leader-coordinated tick decisions.
   - Refine `SyncState` with a monotonic sync sequence / term number to prevent resync rejection when follower is on tick T+1.
3. **Failure detector & grace period:** Monitor `lastHeard` per peer, have the leader coordinate the 10 s grace / no-input decision, and kick disconnected players.
4. **Leader election (Bully algorithm):** Implement `Election`, `OK`, and `Coordinator` messages with monotonic terms and unified priority.
5. **Hole-punch abort & lobby recovery (F3):** Add hole-punch timeout on the matchmaker to notify surviving peers and re-queue them if a node drops during setup.
6. **Start barrier (F4):** Add a synchronized start barrier before entering `Playing` so all clients begin tick 0 together.
7. **Performance metrics:** Continuous RTT tracking, effective tick rate, input-to-apply latency, resync counts, and bandwidth logging.
8. **Minimal Bomberman gameplay:** Bombs, destructible blocks, player elimination, and win conditions.
9. **Final report:** Document design evolution (TCP matchmaking, ICE hole punching, monotonic clocks, Chronicles logging) and scalability discussion.
