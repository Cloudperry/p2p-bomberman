# Getting Started

This guide explains how to clone, build, and run the P2P Bomberman Base game client and matchmaking server.

## Prerequisites

- **Git** (submodules are required to build the game client)
- **Nim >= 2.4.0** and **Nimble** (e.g., installed via `choosenim`)
- On **Linux**, see [Linux Build & Runtime Dependencies](linux_dependencies.md) for required system packages (C/C++ toolchain, X11, and OpenGL libraries).
- On **Windows**, see [Windows Build & Runtime Dependencies](windows_dependencies.md) for toolchain, OpenGL driver, and firewall notes.

## Cloning & Submodules

Clone the repository with `--recurse-submodules` so `src/external/rlImGui` is checked out automatically:

```sh
git clone --recurse-submodules https://github.com/Cloudperry/p2p-bomberman.git
```

If you already cloned without `--recurse-submodules` (or pulled submodule updates), run:

```sh
git submodule update --init --recursive
```

## Building

From the repository root:

```sh
nimble build
```

This builds two executables into `bin/`:

- `bin/bomberman-matchmaker` (or `bin\bomberman-matchmaker.exe` on Windows) — TCP matchmaking and UDP NAT-probe server.
- `bin/bomberman-game` (or `bin\bomberman-game.exe` on Windows) — Raylib + Dear ImGui desktop game client.

## Configuration Files (TOML)

Both binaries automatically load a TOML configuration file (unless overridden with `--configFile` / `-c`). CLI flags and environment variables override values from the config file.

Lookup order:
1. User config directory (`$XDG_CONFIG_HOME/p2p-bomberman/<name>.toml`, falling back to `~/.config/p2p-bomberman/<name>.toml` on Linux/macOS or `%APPDATA%\p2p-bomberman\<name>.toml` on Windows).
2. One directory up from the binary: `../config/<name>.toml` (e.g., `config/game.toml` and `config/matchmaker.toml` in this repository or a self-contained release).

## Running the Matchmaker Server

Start the matchmaker on a host reachable by all players (listens on both TCP and UDP port `1999` on `0.0.0.0` by default):

```sh
./bin/bomberman-matchmaker
```

Common options (`./bin/bomberman-matchmaker --help` for the full list):

- `--configFile=<path>` (`-c`) — Explicit path to a TOML configuration file (default lookup: `matchmaker.toml`).
- `--host=0.0.0.0` (`-H`) — Bind interface address.
- `--port=1999` (`-p`) — TCP and UDP port for matchmaking control messages and NAT endpoint discovery.

## Running the Game Client

Start the client (uses `servers = ["127.0.0.1:1999"]` from `config/game.toml` by default):

```sh
./bin/bomberman-game
```

To connect to one or more remote matchmakers in failover priority order:

```sh
./bin/bomberman-game --servers=192.168.1.10:1999
./bin/bomberman-game --servers=192.168.1.10:1999 --servers=192.168.1.11:1999
```

You can also list multiple servers in `game.toml` (each entry accepts `"host"` or `"host:port"`, defaulting to port `1999`):

```toml
servers = ["192.168.1.10:1999", "192.168.1.11:1999"]
```

Clients try servers in order from first to last and switch immediately to the next server on connect timeout or disconnect (wrapping from the last server back to the first).

Common options (`./bin/bomberman-game --help` for the full list):

- `--configFile=<path>` (`-c`) — Explicit path to a TOML configuration file (default lookup: `game.toml`).
- `--servers=<host[:port]>` (`-s`) — Matchmaker server in priority order (repeatable).
- `--p2pPort=0` (`-P`) — Local UDP port for P2P gameplay (`0` lets the OS pick an ephemeral port).

## Playing

1. When the window opens, the client starts in the **Idle** state inside the **Matchmaking** window.
2. Adjust the **Lobby size** slider (`2`–`4` players) to match the group size you want to queue for.
3. Click **Find game** to enter the matchmaking queue for that lobby size.
   - While searching, you can click **Leave queue** at any time to cancel and return to **Idle**.
4. Once enough players have queued for the same lobby size, peers automatically perform NAT hole punching and P2P handshakes, then enter gameplay.
5. Move your player on the grid with **WASD** or the **Arrow keys**. Press **Space** to drop a bomb.
   - Each player can have up to two active bombs. Bombs detonate after three seconds and blast up to three tiles in each cardinal direction; arena walls stop the blast.
   - Players caught in a blast are eliminated and remain in the match as spectators. When only one player remains alive, that player wins and clients return to matchmaking after three seconds.
   - Press **F1** during gameplay to toggle debug fault injection that randomly drops 50% of outbound inputs sent to peers while still executing all inputs locally (useful for demonstrating desync detection and leader `SyncState` recovery).

For quick local multi-client testing on one machine, see [Local Testing Scripts](../dev/local_testing.md).
