# P2P Bomberman Base (Distributed Systems Project)

Minimalistic base for a grid-based P2P Bomberman-style game using:

- [Paycei/naylib](https://github.com/Paycei/naylib) for windowing and 2D rendering
- [treeform/vmath](https://github.com/treeform/vmath) for vector math
- TCP (`std/net`) for client-server matchmaking and raw UDP (`std/net`) for NAT endpoint discovery
- Raw UDP (`std/net`) for ICE-style peer-to-peer hole punching, handshaking, and gameplay state sync
- `Input.nim` (adapted from `nim-fps-game`) for grid-based player movement
- [status-im/nim-confutils](https://github.com/status-im/nim-confutils) for CLI argument parsing

## Layout

- `DistributedSystemsProject.nimble` — Package metadata, dependencies, and build targets (`distributed-systems`, `matchmaker`)
- `config.nims` — Shared Nim compiler settings
- `src/NetCommon.nim` — Shared UDP endpoint types, IPv4 resolution, and generic non-blocking UDP socket helpers
- `src/MatchmakerProtocol.nim` — Client-matchmaker TCP messages, length-prefixed framing, and UDP NAT-probe messages
- `src/PeerProtocol.nim` — Raw UDP peer-to-peer protocol (hole punch, handshake, inputs/checksums, leader sync)
- `src/GameSimulation.nim` — Deterministic grid simulation state and tick logic
- `src/GameNetworking.nim` — Client matchmaking connection, ICE hole punching, and lockstep P2P tick synchronization
- `src/GameClient.nim` — Desktop game client with CLI flags, keyboard input, and Raylib rendering
- `src/Input.nim` — Action-mapped input system adapted from `nim-fps-game`
- `src/RaylibConverters.nim` — Implicit conversions between Nim/`vmath` types and Raylib types
- `src/Matchmaker.nim` — Matchmaking server pairing configurable lobbies and coordinating NAT hole punching

## Build & Run

```sh
nimble build
```

Run the matchmaker in one terminal (listens on TCP `0.0.0.0:1999` and UDP probe port `1999`, lobby size `2` by default):

```sh
./bin/matchmaker
# or customize bind interface / TCP port / UDP probe port / lobby size:
./bin/matchmaker --host=0.0.0.0 --port=1999 --probePort=1999 --lobbySize=3
```

Run game clients matching the lobby size (connects to `127.0.0.1:1999` by default, or specify `--host` / `--port` / `--probePort` / `--p2pPort`):

```sh
./bin/distributed-systems --host=192.168.1.10 --port=1999
```

Use `--help` on either binary to see all CLI options.
