# Getting Started

This guide explains how to build and run the P2P Bomberman Base game client and matchmaking server.

## Prerequisites

- **Nim >= 2.4.0** and **Nimble** (e.g., installed via `choosenim`)
- On **Linux**, see [Linux Build & Runtime Dependencies](linux_dependencies.md) for required system packages (C/C++ toolchain, X11, and OpenGL libraries).
- On **Windows**, see [Windows Build & Runtime Dependencies](windows_dependencies.md) for toolchain, OpenGL driver, and firewall notes.

## Building

From the repository root:

```sh
nimble build
```

This builds two executables into `bin/`:

- `bin/matchmaker` (or `bin\matchmaker.exe` on Windows) — TCP matchmaking and UDP NAT-probe server.
- `bin/distributed-systems` (or `bin\distributed-systems.exe` on Windows) — Raylib + Dear ImGui desktop game client.

## Running the Matchmaker Server

Start the matchmaker on a host reachable by all players (defaults to TCP `0.0.0.0:1999` and UDP NAT-probe port `1999`):

```sh
./bin/matchmaker
```

Common options (`./bin/matchmaker --help` for the full list):

- `--host=0.0.0.0` (`-H`) — Bind interface address.
- `--port=1999` (`-p`) — TCP port for matchmaking control messages.
- `--probePort=0` (`-u`) — UDP port for NAT endpoint discovery (`0` reuses `--port`).

## Running the Game Client

Start the client (connects to `127.0.0.1:1999` by default):

```sh
./bin/distributed-systems
```

To connect to a remote matchmaker:

```sh
./bin/distributed-systems --host=192.168.1.10 --port=1999
```

Common options (`./bin/distributed-systems --help` for the full list):

- `--host=127.0.0.1` (`-H`) — Matchmaker IP address or hostname.
- `--port=1999` (`-p`) — Matchmaker TCP port.
- `--probePort=0` (`-u`) — Matchmaker UDP NAT-probe port (`0` reuses `--port`).
- `--p2pPort=0` (`-P`) — Local UDP port for P2P gameplay (`0` lets the OS pick an ephemeral port).

## Playing

1. When the window opens, the client starts in the **Idle** state inside the **Matchmaking** window.
2. Adjust the **Lobby size** slider (`2`–`4` players) to match the group size you want to queue for.
3. Click **Find game** to enter the matchmaking queue for that lobby size.
   - While searching, you can click **Leave queue** at any time to cancel and return to **Idle**.
4. Once enough players have queued for the same lobby size, peers automatically perform NAT hole punching and P2P handshakes, then enter gameplay.
5. Move your player on the grid with **WASD** or the **Arrow keys**. Press **Space** to drop a bomb.
   - Each player can have up to two active bombs. Bombs detonate after three seconds and blast up to three tiles in each cardinal direction; arena walls stop the blast.
   - Players caught in a blast are eliminated and remain in the match as spectators.

For quick local multi-client testing on one machine, see [Local Testing Scripts](../dev/local_testing.md).
