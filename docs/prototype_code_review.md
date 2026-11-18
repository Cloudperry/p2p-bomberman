# Code review: P2P Bomberman AI prototype

Reviewed at commit `5770a1e` (about 1.5k lines in `src/`). Both binaries pass `nim check` with no errors. This review covers three things: the course requirements in `DSProject-description-2026.pdf`, the design plan (LaTeX), and implementation defects.

---

## 1. Course requirements: what's covered

| Requirement | Status | Notes |
|---|---|---|
| ≥3 nodes on separate machines, each with its own IP | ⚠️ Possible, not demonstrated | Full-mesh UDP works across hosts. **But** the default `--lobbySize` is 2 ([Matchmaker.nim#L16](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L16)), and the client always opens a Raylib window ([Game.nim#L648-L666](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L648-L666)), so it **cannot run on the headless `svm-11*` VMs**. |
| Each node talks to ≥2 others | ✅ when lobby ≥ 3 | Peers form a full mesh, and the matchmaker talks to every client. |
| Nodes express state / readiness | 🟡 Partial | Readiness exists during setup (`pmHandshake` ack, `csPeerReady`). Once the game starts there is none: no "alive", "leaving" or "leader" announcements. |
| Log all important events | 🟡 Partial | NAT and matchmaking events go to stdout via `echo`. There are no timestamps, no node IDs and no log file. Gameplay and distribution events (tick advance, checksum mismatch, resync, timeouts) are **not logged**. |
| (a) Shared distributed state | ✅ Basic | Lockstep replicated state: tick, per-tick input table, checksum history ([Game.nim#L120-L130](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L120-L130)). |
| (b) Synchronization & consistency | 🟡 Partial and buggy | Lockstep, checksums and leader resync exist, but there are correctness bugs (see §3, issues C1–C5). |
| (c) Consensus / leader election | ❌ Missing | The matchmaker picks the leader centrally. Peers never run an election. `leaderOrder` is received but never used ([Game.nim#L364](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L364)). |
| (d) Fault tolerance | ❌ Missing | No failure detector (`lastHeard` is written but never read). No handling of a peer crash during hole punching or gameplay. No rejoin. |
| (e) Scalability (report only) | ❌ Not addressed | One single-threaded matchmaker. O(n) queue scan per probe. The O(n²) full mesh is fine for 4 players, but the report has to discuss sharding or regional matchmakers. |
| Performance evaluation | ❌ Missing | RTT is measured once during the handshake and then thrown away. Nothing measures tick rate, input latency, resync count or bandwidth. |
| Scaling demo (3 → 4 → 5+ nodes) | 🟡 | Lobby size is configurable, but spawn points and colours only exist for 4 players ([Game.nim#L155-L160](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L155-L160)). Players 5+ overlap. |
| Code readability / report↔code mapping | 🟡 | [Game.nim](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim) is one 670-line file that mixes the matchmaking client, NAT, lockstep, sync and rendering. That makes it hard to point to "where consensus happens". |

> [!IMPORTANT]
> The prototype is AI-generated, so the AI usage section of the final report has to say so, including the prompts.

---

## 2. Design plan vs. implementation

| Design plan item | Status | Where / gap |
|---|---|---|
| 4-player lobbies | 🟡 | Configurable, default 2 |
| Find game / Match found / Start NAT hole punch | ✅ | `csFindGame`, `csMatchFound`, `csStartHolePunch` |
| Peer handshake (hole punching) | ✅ | `pmHolePunch` + `pmHandshake` with ack and RTT. Also does STUN-like endpoint discovery through the matchmaker (`csRegisterP2p`/`csProbeAck`) and a port-scan fallback for symmetric NATs |
| Start game + connection-quality report | 🟡 | Clients report only a single **average** ping ([ClientServerProtocol.nim#L41-L42](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/ClientServerProtocol.nim#L41-L42)), not per-peer quality. Each RTT is one sample. |
| Leave queue | 🟡 | The server handles it. The client never sends it (for example on window close). |
| Matchmaker assigns **player IDs from the heuristic** | ❌ | IDs are queue order `0..n-1` ([Matchmaker.nim#L121](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L121)). Ranking is a separate list. The bully algorithm needs one consistent priority. |
| Initial leader = best average ping | ✅ | [`computeLeaderOrder`](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L86-L93) |
| Matchmaker leaves after start | ✅ | [Game.nim#L372](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L372) |
| Matchmaking over TCP | ⚠️ Deviation | Uses `netty` (reliable UDP). Either change it or document the change in the appendix. |
| Inputs + checksum, empty inputs as heartbeat | 🟡 | Sent every tick (so effectively a heartbeat), but nothing uses them for failure detection. Checksums go to everyone, not just the leader. |
| Leader detects mismatch and sends sync state | 🟡 Buggy | See C1–C3 |
| Disconnected player: 10 s grace, treated as no input, then kicked | ❌ | What exists instead is a **0.5 s per-tick fallback** that each node decides on its own (C4) |
| Game freezes when the leader disconnects; succession / bully election | ❌ | Not implemented |
| Clock sync | ❌ | Not implemented. Plain lockstep doesn't strictly need it. Either implement it (for example Cristian's algorithm against the leader, to pace ticks) or drop it from the design. |
| Rejoin / add players mid-game | ❌ | There's no rendezvous once the matchmaker has left, and a restarted client gets a new port. **This is also a design gap**: you need to decide how a rejoining peer finds the lobby again. |
| Bomberman gameplay | ❌ | Only grid movement. No bombs, destructible blocks, deaths or win condition. |

---

## 3. Implementation issues

### Critical: consistency / correctness

**C1. Checksum comparison is off by one tick.** The sender attaches `currentChecksum()`, the state *before* applying tick T ([Game.nim#L556-L562](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L556-L562)). The leader compares it with `localChecksums[T]`, which is stored *after* applying tick T ([Game.nim#L524](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L524), [L431-L437](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L431-L437)). The two only match when nobody moved, so every late or resent input during movement triggers a spurious resync.

**C2. Resync can make a peer send two different inputs for the same tick.** A `pmSyncState` with `syncTick == simTick` resets `sentLocalTick = false` ([Game.nim#L445-L446](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L445-L446)). The peer then sends a *new* input for a tick it already announced. Peers that already simulated that tick used the old input, while the others overwrite it ([L429](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L429)). The result is divergence. A combined C1 + C2 feedback loop is plausible.

**C3. The resync protocol is incomplete.**
- Peers whose tick is *ahead* of the leader's ignore the sync (`syncTick >= simTick`, [L440](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L440)), so their divergence never heals.
- The leader broadcasts a full sync for **every** mismatching packet, including the resends that arrive every 50 ms. That's a sync storm with no rate limit.
- `pmSyncState` has no sender ID and no leader term ([PeerProtocol.nim#L38-L40](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/PeerProtocol.nim#L38-L40)). Any non-leader accepts it from anyone, including a stale ex-leader after a leader change. You'll need a term/epoch number once elections exist.
- Jumping `simTick` forward leaves `tickInputs`, `localChecksums` and `sentInputs` entries for skipped ticks behind forever, because pruning only deletes exactly `simTick-32` ([L525-L528](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L525-L528)).

**C4. The per-tick fallback timeout breaks determinism.** If a peer's input is missing for 0.5 s, each node advances on its own with a zero input ([L564-L567](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L564-L567)). Late inputs are then dropped ([L426](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L426)). Nodes that did receive the input apply it, so state diverges. The "treat as no input" decision has to be **agreed** (for example, decided by the leader and broadcast for an explicit tick). That is a natural place to show consensus. The same mechanism also slows the game to about 2 ticks/s whenever a peer dies.

**C5. One lost packet causes a desync.** Inputs for tick T are resent only while the *sender* is still on tick T ([L568-L576](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L568-L576)). If A already has every input for T and moves on, and A's single T packet to B was lost, B never gets it. B then hits the C4 fallback, and the game diverges. The usual fix is to resend the last *k* inputs redundantly in every packet, or to add per-tick acks.

### High: fault tolerance / liveness

**F1. No failure detection.** `PeerStatus.lastHeard` is updated ([L282](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L282)) but never checked. Neither the leader nor any peer timeout is detected.

**F2. Leader election is missing.** There are no Election, OK/Answer or Coordinator messages, and no use of `leaderOrder`. With a fixed succession list and no messages, peers that disagree about whether the leader is dead (for example during a partial partition) can end up with two leaders.

**F3. A crash during hole punching leaves everyone stuck.** The matchmaker removes only the dead connection from `connToLobby` ([Matchmaker.nim#L165-L172](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L165-L172)). The remaining lobby members are never told and wait forever for `allReady`. The client has no hole-punch timeout either ([Game.nim#L448-L503](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L448-L503)). Neither side tears down the lobby or re-queues players, and there's no relay fallback when punching fails.

**F4. No start barrier.** Clients receive `csStartGame` at slightly different times. An early client can hit the 0.5 s fallback on tick 0 before the others are even playing (C4 again).

### Medium: protocol, NAT and design alignment

- **M1.** [`normalizePeerEndpoint`](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L290-L295) rewrites private peer IPs to the matchmaker's IP. That only works with port-preserving NAT and hairpinning, and it can break LAN play. Sending *both* local and public candidates (ICE-style) and punching both is more robust.
- **M2.** IDs and leader rank are separate concepts (see §2). Decide which value is the bully priority.
- **M3.** Ping is a single RTT sample from the handshake ([L420](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L420)). It includes up to one frame (about 16 ms) of polling delay because packets are only read once per frame. Clients self-report it, so it's unverified.
- **M4.** Wall clock (`epochTime()`) is used for every timeout and for RTT ([L579](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L579)). An NTP adjustment can break timers. Use `std/monotimes`.
- **M5.** `tickAccum` grows without bound while waiting for inputs ([L542-L544](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L542-L544)), then ticks fire every frame to catch up. Clamp it.
- **M6.** `pmInput` with any future tick is stored without a bound ([L426-L429](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim#L426-L429)). A garbage or malicious tick leaks memory. `fromFlatty` on untrusted UDP data can also try huge allocations (`OutOfMemDefect` can't be caught).
- **M7.** Matchmaker memory leak: probe connections are added to `probeConnIds` and then disconnected while messages are being processed ([Matchmaker.nim#L211-L212](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L211-L212)). netty clears `deadConnections` at the start of the next `tick()`, so the cleanup at [L166-L167](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L166-L167) never runs and the set grows forever.
- **M8.** A repeated `csFindGame` from a client already in a lobby queues it again ([Matchmaker.nim#L183-L206](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Matchmaker.nim#L183-L206)).

### Low: code quality

- [Game.nim](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Game.nim) should be split into modules (matchmaking client, NAT/session, lockstep, leader/election, simulation, rendering) so the report can point at code. Its procs also need comments, which code grading checks.
- Dead or unused code: most of the replay system in [Input.nim](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/Input.nim) (recording is always off), `leaderOrder`, `rawEndpoint` (only logged), `csMatchFound.leaderId` (hardcoded `0`), and the client side of `csLeaveQueue`.
- The checksum uses Nim's `hash` ([PeerProtocol.nim#L181-L188](file:///mnt/NasData/Programming/Games/DistributedSystemsProject/src/PeerProtocol.nim#L181-L188)), and flatty serialises platform-sized `int`. Both are fine with identical builds but fragile across Nim versions or 32/64-bit machines. Use explicit-width types and a fixed hash such as FNV-1a.
- There's a hand-written bubble sort in `spawnPlayersFromPeers` (use `algorithm.sort`), and repeated `game.peers[sid]` lookups that could use a `var` binding or `withValue`.
- Input is edge-triggered (`isKeyPressed`), so holding a key doesn't keep moving, and only the last key per 80 ms tick counts.

---

## 4. Remaining work, roughly by grading weight

1. **Headless / bot client mode** with scripted or random inputs, so 3+ nodes can run on the `svm-11*` VMs and the scaling demo is reproducible.
2. **Fix lockstep consistency** (C1–C5): consistent checksum semantics, redundant inputs, no unilateral fallback, a sound resync with sender, term and target tick.
3. **Failure detector** (heartbeat timeouts from `lastHeard`) and the **10 s grace / kick** decision made by the leader.
4. **Leader election** (bully with Election/OK/Coordinator plus a term number), using one consistent priority from the matchmaker.
5. **Hole-punch timeouts**, lobby teardown and re-queueing on the matchmaker.
6. **Structured logging**: timestamped, per node, written to a file, including tick, sync, election and timeout events.
7. **Metrics** for the performance section: RTT over time, effective tick rate, input-to-apply latency, resync count, bytes per second.
8. Minimal Bomberman mechanics (bombs, destructible walls, deaths) so there's game state worth syncing.
9. Report: a scalability discussion (multiple matchmakers, regions, O(n²) mesh) and appendix entries for design changes (UDP instead of TCP, ID assignment, clock sync).
