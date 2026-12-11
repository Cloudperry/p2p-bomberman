# Local Multi-Client Testing Scripts

To test matchmaking, NAT probing, P2P handshakes, and lockstep gameplay on a single machine without manually opening multiple terminals, use the local test scripts in `scripts/`:

- **Linux:** [`scripts/run_local_test.sh`](../../scripts/run_local_test.sh)
- **Windows (PowerShell):** [`scripts/run_local_test.ps1`](../../scripts/run_local_test.ps1)

Both scripts:

1. Create a timestamped log directory under `logs/run_YYYYMMDD_HHMMSS/` (gitignored).
2. Start `bin/bomberman-matchmaker` listening on `127.0.0.1:<port>` (TCP matchmaking + UDP NAT probe on the same port) and redirect its output to `matchmaker.log`.
3. Verify the matchmaker stays alive (fails fast if the port is already in use).
4. Launch `N` instances of `bin/bomberman-game` connected to `127.0.0.1:<port>`, redirecting each client's output to `client_1.log` .. `client_N.log`.
5. Wait until all game client windows are closed — or until you press `Ctrl+C` — and then cleanly terminate the matchmaker and any remaining client processes.

> **Note on `N`:** The client count `N` only requires a positive integer (`N >= 1`) and has **no upper limit**, so you can launch 2, 4, 8, or more clients as the game grows. (The current in-game lobby-size slider supports `MinLobbySize..MaxLobbySize` = `2..4` players until extended.)

---

## Logs

Both the Linux and Windows scripts redirect `stdout` and `stderr` for every spawned process into automatically named files under `logs/` (which is listed in `.gitignore`):

```text
logs/
  run_YYYYMMDD_HHMMSS/
    matchmaker.log
    client_1.log
    client_2.log
    ...
    client_N.log
```

The script prints the exact run log directory on startup so you can inspect or `tail -f` individual process logs while testing.

---

## Prerequisites

Build both binaries first (or pass `--build` / `-Build` to the script):

```sh
nimble build
```

---

## Linux (`scripts/run_local_test.sh`)

### Syntax

```sh
./scripts/run_local_test.sh [OPTIONS] [CLIENTS] [PORT]
```

### Arguments & Options

| Argument / Option | Default | Description |
|---|---|---|
| `CLIENTS` or `-n, --clients N` | `2` | Number of game client instances to launch (any integer `>= 1`). |
| `PORT` or `-p, --port PORT` | `1999` | Local TCP/UDP port for the matchmaker (`1`–`65535`). |
| `-b, --build` | off | Run `nimble build` in the repo root before launching. |
| `-h, --help` | — | Print usage information and exit. |

### Examples

```sh
# Launch matchmaker + 2 clients on 127.0.0.1:1999
./scripts/run_local_test.sh

# Launch 4 clients on default port 1999
./scripts/run_local_test.sh 4

# Launch 8 clients on custom port 2005
./scripts/run_local_test.sh 8 2005

# Rebuild first, then launch 3 clients
./scripts/run_local_test.sh --build --clients 3 --port 1999
```

### Headless Linux Smoke Test

If you are on a headless Linux machine with `xvfb-run` and Mesa installed:

```sh
LIBGL_ALWAYS_SOFTWARE=1 xvfb-run -a -s "-screen 0 960x760x24" ./scripts/run_local_test.sh 3 19991
```

---

## Windows (`scripts/run_local_test.ps1`)

### Syntax

```powershell
.\scripts\run_local_test.ps1 [[-Clients] <int>] [[-Port] <int>] [-Build]
```

### Parameters

| Parameter | Default | Description |
|---|---|---|
| `-Clients` (position 0) | `2` | Number of game client instances to launch (any integer `>= 1`). |
| `-Port` (position 1) | `1999` | Local TCP/UDP port for the matchmaker (`1`–`65535`). |
| `-Build` | off | Run `nimble build` in the repo root before launching. |

### Examples

```powershell
# Launch matchmaker + 2 clients on 127.0.0.1:1999
.\scripts\run_local_test.ps1

# Launch 4 clients on default port 1999
.\scripts\run_local_test.ps1 4

# Rebuild first, then launch 8 clients on port 2005
.\scripts\run_local_test.ps1 -Clients 8 -Port 2005 -Build
```

If Windows PowerShell blocks running local `.ps1` scripts due to the execution policy, bypass it for that invocation:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\run_local_test.ps1 -Clients 4
```

---

## Troubleshooting

- **Missing binaries error:** Run `nimble build` first, or pass `--build` (Linux) / `-Build` (Windows).
- **Matchmaker exits immediately:** Another process is already bound to the selected port. Check `matchmaker.log` in the printed log directory, pass a different port (e.g., `2005`), or stop the existing `bomberman-matchmaker` process.
- **Clients don't match automatically:** Clients start in the `Idle` state. In each window, pick the same **Lobby size** and click **Find game** to enter the same matchmaking bucket.

---

## Headless Matchmaker Scalability Test

Run the matchmaker load test without starting graphical game clients:

```sh
nimble testMatchmakerScalability
```

The test opens 100, 500, and 1,000 simultaneous TCP connections to an ephemeral local
matchmaker. It queues every client for a four-player lobby, advances the server through
the probe timeout, and verifies that every client receives a complete `MatchFound`
roster and `StartHolePunch` message. The test prints elapsed time for each load level and
fails if any level exceeds 10 seconds.
