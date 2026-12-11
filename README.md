# P2P Bomberman (Distributed Systems Project)

A multiplayer grid-based Bomberman prototype built for the Distributed Systems course. The system combines a **lightweight matchmaking and NAT-discovery server** with a **decentralized full-mesh peer-to-peer (P2P) lockstep simulation**, allowing 2+ game nodes across separate machines or networks to maintain a synchronized shared game state without routing gameplay traffic through a central server.

## System Architecture

The system is written in Nim using raw TCP and non-blocking UDP sockets (`std/net`), with Raylib (and a Dear ImGui overlay) providing a minimal 2D graphical interface for the game client.

### Node Roles & Session Lifecycle
1. **Matchmaker & NAT-Probe Server (`bomberman-matchmaker`)** — Listens on TCP for lobby queueing and session coordination, and on UDP (same port) for public NAT endpoint discovery. It only participates during lobby setup and disconnects from the critical path once gameplay begins. Multiple independent matchmaker instances can be configured in client priority order for failover.
2. **Game Clients (`bomberman-game`)** — Each game client acts as a game node in the P2P mesh and progresses through four phases (`Idle` → `Searching` → `HolePunching` → `Playing`):
   - **Discovery & Lobby Pairing (`Searching`)**: Clients open a TCP control connection to the first reachable matchmaker from their configured server list (failing over immediately to the next server on timeout or disconnect) and send UDP probe packets so the server learns both their LAN address and their public NAT-mapped address.
   - **NAT Traversal & Readiness (`HolePunching`)**: Once enough players queue for the requested lobby size, the matchmaker distributes all peers' LAN + public UDP candidate endpoints. Game nodes perform ICE-style UDP hole punching and bidirectional handshakes directly with every other peer, measure pairwise RTT, and report readiness (`PeerReady`) back to the matchmaker. If a player disconnects before the match starts, the matchmaker disbands the lobby and the remaining clients requeue.
   - **Leader Selection & Gameplay Start (`Playing`)**: Once all peers are ready, the matchmaker computes a deterministic leader preference order ranked by lowest average peer RTT (`StartGame`) and starts the match. Gameplay then runs directly peer-to-peer over a full UDP mesh (`N` game nodes each exchanging datagrams with all `N - 1` other nodes).

### Distributed Systems Properties
- **Shared Replicated State**: Every game node maintains a full local copy of the deterministic arena and player state (`GameSim`) and logs key matchmaking, NAT traversal, leader election, and synchronization events.
- **Synchronization & Consistency**: Gameplay advances in discrete lockstep ticks. Game nodes broadcast their per-tick player actions (`PeerInput`) over UDP; once inputs for tick `T` arrive from all peers, every game node executes the exact same deterministic tick transition.
- **Bully Leader Election & Desync Recovery**: Peers elect and maintain a leader using the Bully algorithm ranked by the matchmaker's RTT priority order (`Election`, `ElectionOk`, and `Coordinator` UDP messages with retries/periodic re-announcements for packet-loss tolerance). When the leader stops responding, peers send `Election` to higher-priority peers; higher-priority peers reply `ElectionOk` and take over the election, and the highest-priority responsive peer broadcasts `Coordinator` with an incremented `leaderTerm` and current tick. Returning higher-priority peers sync with a newer lower-priority coordinator via `SyncState` before preempting it so the match does not rewind. `PeerInput` carries a `GameSim` state hash (`std/hashes`); the leader compares peer hashes and ticks against its local state and broadcasts a term-fenced `SyncState` snapshot (`syncSeq`, `GameSim`, and `syncLeaderTerm`) if divergence or lag is detected.
- **Packet Loss & Disconnects**: Clients retransmit inputs while waiting on a tick and advance after a bounded timeout. After 0.5 seconds of silence, a client treats missing inputs from that peer as empty. The peer can resume sending inputs during the next 10 seconds. When the grace period expires, the client eliminates the peer's player, discards their buffered inputs, and ignores their packets for the rest of the match. If only one player is alive, that player wins.

---

## Codebase Overview

If you are new to the repository or reviewing the implementation, start from the two **program entry points** (`src/GameClient.nim` and `src/Matchmaker.nim`), which wire together the core networking and simulation modules:

### Program Entry Points
- **[`src/GameClient.nim`](src/GameClient.nim)** (`bomberman-game`) — Game client executable: CLI/TOML configuration, Raylib 2D arena rendering, Dear ImGui lobby/network status UI, keyboard input capture, and the main loop connecting `GameNetworking` events to `GameSimulation`.
- **[`src/Matchmaker.nim`](src/Matchmaker.nim)** (`bomberman-matchmaker`) — Headless matchmaker executable: non-blocking TCP server and UDP NAT-probe listener that groups queued players by lobby size, initiates UDP hole punching, and computes the RTT-ranked initial leader order.

### Core Distributed & Gameplay Logic
- **[`src/GameNetworking.nim`](src/GameNetworking.nim)** — Client-side distributed state machine (`Searching` → `HolePunching` → `Playing`): priority-ordered matchmaker failover, NAT probe registration, ICE-style UDP candidate probing and RTT handshakes, lockstep per-tick input buffering and retransmission, disconnect/grace-period handling, Bully leader election, and state hash verification / `SyncState` recovery.
- **[`src/GameSimulation.nim`](src/GameSimulation.nim)** — Headless deterministic grid simulation (`GameSim`): player movement, bomb placement and detonation, player elimination, win detection, arena walkability rules, and `stepTick`.

### Wire Protocols & Socket Transport
- **[`src/PeerProtocol.nim`](src/PeerProtocol.nim)** — Peer-to-peer UDP datagram messages (`HolePunch`, `Handshake`, `PeerInput`, `SyncState`, `Election`, `ElectionOk`, `Coordinator`) and non-blocking P2P socket polling.
- **[`src/MatchmakerProtocol.nim`](src/MatchmakerProtocol.nim)** — Client–matchmaker length-prefixed TCP messages (`FindGame`, `MatchFound`, `StartHolePunch`, `PeerReady`, `StartGame`, …) and UDP NAT-probe packets (`ProbeRegister`, `ProbeKeepAlive`).
- **[`src/NetCommon.nim`](src/NetCommon.nim)** — Shared IPv4/IPv6 endpoint types, ICE candidate deduplication, monotonic clock helpers, and non-blocking UDP send/receive primitives.

> **Supporting helpers & external code:** Low-level plumbing lives in [`src/AppConfig.nim`](src/AppConfig.nim) and `config/` (TOML config discovery/loading for `game.toml` and `matchmaker.toml`), [`src/Input.nim`](src/Input.nim) and [`src/CircularBuffer.nim`](src/CircularBuffer.nim) (action input encoding and ring buffer), [`src/CompactFlatty.nim`](src/CompactFlatty.nim) and [`src/RaylibConverters.nim`](src/RaylibConverters.nim) (binary enum serialization and Raylib type conversions), and `src/external/` (`rlImGui` Git submodule bridging Raylib and Dear ImGui).

---

## Cloning, Building & Running

### 1. Clone the Repository (Including Submodules)

The game client uses a Git submodule under `src/external/rlImGui`. Clone with `--recurse-submodules`:

```sh
git clone --recurse-submodules https://github.com/Cloudperry/p2p-bomberman.git
```

If you already cloned without `--recurse-submodules` (or pulled submodule updates), initialize submodules from the repository root:

```sh
git submodule update --init --recursive
```

### 2. Build

Requires Nim (`>= 2.4.0`) and system C/C++ + OpenGL libraries for Raylib (see [Linux](docs/user/linux_dependencies.md) and [Windows](docs/user/windows_dependencies.md) dependency guides):

```sh
nimble build
```

This compiles `bin/bomberman-matchmaker` (headless server) and `bin/bomberman-game` (game client).

### 3. Run Across Separate Nodes / VMs (or Locally)

To run across multiple machines or VMs, start one or more matchmaker instances on reachable hosts and point each game client (e.g., on 3 or more separate machines or VMs) to their addresses:

```sh
# Matchmaker host (listens on TCP + UDP port 1999 by default)
./bin/bomberman-matchmaker --host=0.0.0.0 --port=1999

# Each game node / VM (repeat --servers in priority order for failover)
./bin/bomberman-game --servers=<primary-ip>:1999 --servers=<backup-ip>:1999
```

Both binaries also load TOML configuration files automatically (`$XDG_CONFIG_HOME/p2p-bomberman/<name>.toml` first, falling back to `../config/<name>.toml` relative to the executable, or `--configFile=<path>`). In `game.toml`, configure `servers = ["<primary>:1999", "<backup>:1999"]` for automatic failover. In each client window, select the target **Lobby size** (e.g., `3` or `4`) and click **Find game**. Pass `--help` to either binary to see all CLI flags (including custom P2P UDP ports).

For quick single-machine development testing, helper scripts in `scripts/` launch a local matchmaker and `N` game clients with per-process logs under `logs/`:

```sh
# Linux (e.g., 3 local game clients)
./scripts/run_local_test.sh 3

# Windows (PowerShell)
.\scripts\run_local_test.ps1 3
```

---

## Automated Tests

Headless automated tests live under `tests/` and cover TOML config loading (`t_config.nim`), simulation determinism under varying input orders (`t_simulation_determinism.nim`), end-to-end matchmaking, matchmaker failover, and UDP hole punching (`t_matchmaking_flow.nim`), and multi-peer UDP lockstep synchronization, Bully leader election, and leader `SyncState` desync recovery (`t_lockstep_sync.nim`):

```sh
nimble test
```

To exercise the matchmaker with 100, 500, and 1,000 simultaneous clients:

```sh
nimble testMatchmakerScalability
```

The headless load test verifies that every client is accepted, queued, assigned to a
four-player lobby, and sent the hole-punching start signal. It also reports each run's
elapsed time and rejects runs that take longer than 10 seconds.

---

## Documentation

### User & Setup Guides (`docs/user/`)
- [Getting Started](docs/user/getting_started.md) — Detailed setup, CLI options, matchmaking UI, and controls
- [Linux Dependencies](docs/user/linux_dependencies.md) — Required Linux toolchain and X11/OpenGL packages
- [Windows Dependencies](docs/user/windows_dependencies.md) — Required Windows MinGW-w64 toolchain and runtime notes

### Developer & Design Docs (`docs/dev/`)
- [Local Testing Scripts](docs/dev/local_testing.md) — Multi-client local runner usage and log inspection
- [Architecture & Lockstep Migration Plan](docs/dev/plan_architecture_and_migration.md) — Design notes for the lockstep P2P architecture (historical planning document)
- [Initial Prototype Review](docs/dev/prototype_code_review.md) — Early review of the pre-lockstep prototype against course requirements (historical snapshot)
