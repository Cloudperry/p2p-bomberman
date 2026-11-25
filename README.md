# P2P Bomberman Base (Distributed Systems Project)

Minimalistic base for a grid-based P2P Bomberman-style game using:

- [Paycei/naylib](https://github.com/Paycei/naylib) for windowing and 2D rendering
- [dinau/imguin](https://github.com/dinau/imguin) + `rlImGui` for Dear ImGui matchmaking/debug UI
- [treeform/vmath](https://github.com/treeform/vmath) for vector math
- [treeform/flatty](https://github.com/treeform/flatty) for binary message serialization
- TCP (`std/net`) for client-server matchmaking and raw UDP (`std/net`) for NAT endpoint discovery
- Raw UDP (`std/net`) for ICE-style peer-to-peer hole punching, handshaking, and gameplay state sync
- `Input.nim` (adapted from `nim-fps-game`) for grid-based player movement
- [status-im/nim-confutils](https://github.com/status-im/nim-confutils) for CLI argument parsing
- [status-im/nim-chronicles](https://github.com/status-im/nim-chronicles) for structured logging

## Layout

- `DistributedSystemsProject.nimble` — Package metadata, dependencies, and build targets (`distributed-systems`, `matchmaker`)
- `config.nims` — Shared Nim compiler settings
- `src/NetCommon.nim` — Shared UDP endpoint types, IPv4 resolution, and generic non-blocking UDP socket helpers
- `src/MatchmakerProtocol.nim` — Client-matchmaker TCP messages, length-prefixed framing, and UDP NAT-probe messages
- `src/PeerProtocol.nim` — Raw UDP peer-to-peer protocol (hole punch, handshake, inputs/checksums, leader sync)
- `src/GameSimulation.nim` — Deterministic grid simulation state and tick logic
- `src/GameNetworking.nim` — Client matchmaking connection, ICE hole punching, and lockstep P2P tick synchronization
- `src/GameClient.nim` — Desktop game client with CLI flags, keyboard input, Raylib rendering, and Dear ImGui matchmaking UI
- `src/RlImGui.nim` & `src/rlimgui/` — `rlImGui` C++ backend and Nim wrapper bridging `naylib` and `imguin`
- `src/Input.nim` — Action-mapped input system adapted from `nim-fps-game`
- `src/RaylibConverters.nim` — Implicit conversions between Nim/`vmath` types and Raylib types
- `src/Matchmaker.nim` — Matchmaking server pairing players by requested lobby size and coordinating NAT hole punching
- `scripts/` — Local multi-client testing scripts for Linux (`run_local_test.sh`) and Windows (`run_local_test.ps1`)
- `docs/` — Project documentation split into `user/` and `dev/` (including planning documents)

## Quick Start

```sh
nimble build
```

To quickly test locally with a matchmaker and `N` game clients (e.g. `2` or `4`):

```sh
# Linux
./scripts/run_local_test.sh 2

# Windows (PowerShell)
.\scripts\run_local_test.ps1 2
```

Or run the binaries manually:

```sh
# Terminal 1: matchmaker server (TCP + UDP probe on 0.0.0.0:1999 by default)
./bin/matchmaker

# Terminal 2+: game clients (connect to 127.0.0.1:1999 by default)
./bin/distributed-systems --host=127.0.0.1 --port=1999
```

Use `--help` on either binary to see all CLI options.

## Documentation

### User Documentation (`docs/user/`)
- [Getting Started](docs/user/getting_started.md) — Building, CLI options, matchmaking UI, and controls
- [Linux Build & Runtime Dependencies](docs/user/linux_dependencies.md) — Required Linux system packages and runtime libraries
- [Windows Build & Runtime Dependencies](docs/user/windows_dependencies.md) — Required Windows toolchain, runtime DLLs, and GPU/firewall notes

### Developer & Planning Documentation (`docs/dev/`)
- [Local Testing Scripts](docs/dev/local_testing.md) — Running local multi-client tests on Linux and Windows
- [Prototype Code Review](docs/dev/prototype_code_review.md) — Review of the initial prototype against course requirements and defects
- [Plan: Architecture Overview & Lockstep Migration](docs/dev/plan_architecture_and_migration.md) — Planning document covering system limitations and lockstep migration roadmap
- API documentation can be generated into `docs/generated/` via `nimble gendocs`
