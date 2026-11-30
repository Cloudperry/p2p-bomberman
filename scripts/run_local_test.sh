#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

CLIENTS=2
PORT=1999
BUILD=0
HOST="127.0.0.1"

usage() {
  cat <<'EOF'
Usage: run_local_test.sh [OPTIONS] [CLIENTS] [PORT]

Starts the local matchmaker server on 127.0.0.1 and launches N game clients
connecting to it. Redirects each process's stdout and stderr to automatically
named log files under logs/run_YYYYMMDD_HHMMSS/. Automatically shuts down the
matchmaker once all clients exit or when interrupted with Ctrl+C.

Positional arguments:
  CLIENTS             Number of game clients to launch (positive integer, unchecked upper bound; default: 2)
  PORT                Local TCP/UDP port for the matchmaker (default: 1999)

Options:
  -n, --clients N     Number of game clients to launch (positive integer)
  -p, --port PORT     Local TCP/UDP port for the matchmaker
  -b, --build         Run `nimble build` before launching
  -h, --help          Show this help message and exit

Examples:
  ./scripts/run_local_test.sh
  ./scripts/run_local_test.sh 4
  ./scripts/run_local_test.sh 8 2005
  ./scripts/run_local_test.sh --build --clients 3 --port 1999
EOF
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--clients)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires an argument" >&2; exit 1; }
      CLIENTS="$2"
      shift 2
      ;;
    -p|--port)
      [[ $# -ge 2 ]] || { echo "Error: $1 requires an argument" >&2; exit 1; }
      PORT="$2"
      shift 2
      ;;
    -b|--build)
      BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Error: Unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ ${#POSITIONAL[@]} -ge 1 ]]; then
  CLIENTS="${POSITIONAL[0]}"
fi
if [[ ${#POSITIONAL[@]} -ge 2 ]]; then
  PORT="${POSITIONAL[1]}"
fi
if [[ ${#POSITIONAL[@]} -gt 2 ]]; then
  echo "Error: Too many positional arguments" >&2
  usage >&2
  exit 1
fi

if ! [[ "$CLIENTS" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: CLIENTS must be a positive integer (got '$CLIENTS')" >&2
  exit 1
fi

if ! [[ "$PORT" =~ ^[1-9][0-9]*$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "Error: PORT must be an integer between 1 and 65535 (got '$PORT')" >&2
  exit 1
fi

MATCHMAKER_BIN="$ROOT_DIR/bin/bomberman-matchmaker"
CLIENT_BIN="$ROOT_DIR/bin/bomberman-game"

if (( BUILD == 1 )); then
  echo "[run_local_test] Building binaries via nimble build..."
  (cd "$ROOT_DIR" && nimble build)
fi

if [[ ! -x "$MATCHMAKER_BIN" || ! -x "$CLIENT_BIN" ]]; then
  echo "Error: Missing binaries in '$ROOT_DIR/bin/'." >&2
  echo "Run 'nimble build' (or re-run this script with --build) first." >&2
  exit 1
fi

RUN_STAMP="$(date +%Y%m%d_%H%M%S)"
LOG_DIR="$ROOT_DIR/logs/run_${RUN_STAMP}"
mkdir -p "$LOG_DIR"
MATCHMAKER_LOG="$LOG_DIR/matchmaker.log"

MATCHMAKER_PID=""
CLIENT_PIDS=()

cleanup() {
  local exit_code=$?
  trap - EXIT INT TERM

  for pid in "${CLIENT_PIDS[@]:-}"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done

  if [[ -n "$MATCHMAKER_PID" ]] && kill -0 "$MATCHMAKER_PID" 2>/dev/null; then
    echo "[run_local_test] Stopping matchmaker (PID $MATCHMAKER_PID)..."
    kill "$MATCHMAKER_PID" 2>/dev/null || true
  fi

  wait 2>/dev/null || true
  exit "$exit_code"
}

trap cleanup EXIT INT TERM

echo "[run_local_test] Logs directory: $LOG_DIR"
echo "[run_local_test] Starting matchmaker on $HOST:$PORT..."
"$MATCHMAKER_BIN" --host="$HOST" --port="$PORT" > "$MATCHMAKER_LOG" 2>&1 &
MATCHMAKER_PID=$!

sleep 0.25
if ! kill -0 "$MATCHMAKER_PID" 2>/dev/null; then
  echo "Error: Matchmaker exited immediately (is port $PORT already in use?)." >&2
  echo "See log: $MATCHMAKER_LOG" >&2
  exit 1
fi

echo "[run_local_test] Launching $CLIENTS client(s) connecting to $HOST:$PORT..."
for (( i = 1; i <= CLIENTS; i++ )); do
  client_log="$LOG_DIR/client_${i}.log"
  "$CLIENT_BIN" --host="$HOST" --port="$PORT" > "$client_log" 2>&1 &
  CLIENT_PIDS+=("$!")
done

echo "[run_local_test] Running ($CLIENTS client(s)). Close all game windows or press Ctrl+C to stop."
for pid in "${CLIENT_PIDS[@]}"; do
  wait "$pid" || true
done
