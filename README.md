# P2P Bomberman Base (Distributed Systems Project)

Minimalistic base for a grid-based P2P Bomberman-style game using:

- [Paycei/naylib](https://github.com/Paycei/naylib) for windowing and 2D rendering
- [treeform/vmath](https://github.com/treeform/vmath) for vector math
- [treeform/netty](https://github.com/treeform/netty) for client-server matchmaking communication
- Raw UDP (`std/net`) for peer-to-peer hole punching, handshaking, and gameplay state sync
- `Input.nim` (adapted from `nim-fps-game`) for grid-based player movement

## Layout

- `DistributedSystemsProject.nimble` — Package metadata, dependencies, and build targets (`distributed-systems`, `matchmaker`)
- `config.nims` — Shared Nim compiler settings
- `src/ClientServerProtocol.nim` — Client-matchmaker message types and `netty` framing helpers
- `src/PeerProtocol.nim` — Raw UDP peer-to-peer protocol (hole punch, handshake, inputs/checksums, leader sync)
- `src/Input.nim` — Action-mapped input system adapted from `nim-fps-game`
- `src/RaylibConverters.nim` — Implicit conversions between Nim/`vmath` types and Raylib types
- `src/Matchmaker.nim` — Matchmaking server pairing 2 players and coordinating NAT hole punching
- `src/Game.nim` — Client matchmaking, P2P session, grid simulation, and Raylib rendering

## Build & Run

```sh
nimble build
```

Run the matchmaker in one terminal and two game clients in separate terminals:

```sh
./bin/matchmaker
./bin/distributed-systems
./bin/distributed-systems
```
