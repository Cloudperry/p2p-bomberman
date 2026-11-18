# P2P Bomberman Base (Distributed Systems Project)

Minimalistic base for a grid-based P2P Bomberman-style game using:

- [Paycei/naylib](https://github.com/Paycei/naylib) for windowing and 2D rendering
- [treeform/vmath](https://github.com/treeform/vmath) for vector math
- [treeform/netty](https://github.com/treeform/netty) for client-server matchmaking communication
- Raw UDP (`std/net`) for peer-to-peer hole punching, handshaking, and gameplay state sync
- `Input.nim` (adapted from `nim-fps-game`) for grid-based player movement
- [status-im/nim-confutils](https://github.com/status-im/nim-confutils) for CLI argument parsing

## Layout

- `DistributedSystemsProject.nimble` — Package metadata, dependencies, and build targets (`distributed-systems`, `matchmaker`)
- `config.nims` — Shared Nim compiler settings
- `src/ClientServerProtocol.nim` — Client-matchmaker message types and `netty` framing helpers
- `src/PeerProtocol.nim` — Raw UDP peer-to-peer protocol (hole punch, handshake, inputs/checksums, leader sync)
- `src/Input.nim` — Action-mapped input system adapted from `nim-fps-game`
- `src/RaylibConverters.nim` — Implicit conversions between Nim/`vmath` types and Raylib types
- `src/Matchmaker.nim` — Matchmaking server pairing configurable lobbies and coordinating NAT hole punching
- `src/Game.nim` — Client matchmaking, P2P session, grid simulation, and Raylib rendering

## Build & Run

```sh
nimble build
```

Run the matchmaker in one terminal (listens on `0.0.0.0:1999`, lobby size `2` by default):

```sh
./bin/matchmaker
# or customize bind interface / port / lobby size:
./bin/matchmaker --host=0.0.0.0 --port=1999 --lobbySize=3
```

Run game clients matching the lobby size (connects to `127.0.0.1:1999` by default, or specify `--host` / `--port` / `--p2pPort`):

```sh
./bin/distributed-systems --host=192.168.1.10 --port=1999
```

Use `--help` on either binary to see all CLI options.
