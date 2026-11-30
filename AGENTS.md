## Nim
Before writing, reviewing, or debugging Nim code, read and follow the matching
`nim-*` skill (`SKILL.md`) under `.agents/skills/planetis-m/` subfolders.

### Nim Language Server MCP (`nimlangserver`)
If the `nimlangserver` MCP tools (`nimFindSymbols`, `nimFindReferences`,
`nimListSymbols`, `nimFindTypeDefinition`, `nimCheckFile`, `nimCheckProject`)
are available in your environment and relevant to your task (symbol lookup,
references, type resolution, or Nim diagnostics), prefer them over grep or
manual file scanning, and follow `.agents/skills/nim-mcp-tools/SKILL.md`.
If the MCP server is not installed or unavailable in the current session, fall
back to standard search tools and `nimble build`.

## Testing
Tests live under `tests/` and use `status-im/nim-unittest2` (`suite` / `test` /
`check`, taking precedence over the `doAssert`-only convention in `nim-testing`).

- Run all tests: `nimble test`
- Run a single test file: `nimble c -r tests/<file>.nim` (Chronicles defaults to
  `ERROR` in `tests/config.nims`; pass `-d:chronicles_log_level=INFO` when debugging)

### Tests to Update on Architectural or Gameplay Changes
- `tests/t_simulation_determinism.nim` — Verifies deterministic `GameSim`
  initialization, `stepTick` execution under different `Table` input insertion
  orders, and `currentChecksum()` agreement. Update whenever `GameSim` fields,
  `ActionNames`/`actions`, collision/resolution order, or checksum coverage
  changes (especially when adding core Bomberman mechanics such as bombs,
  timers, chain explosions, destructible tiles, and powerups).
- `tests/t_lockstep_sync.nim` — Headless multi-peer UDP integration suite whose
  `stepPeer` helper mirrors `GameClient.update`'s `NetEvent` loop. Update
  whenever `NetEvent`, `PeerMsg`, sub-tick/history input buffering, `SyncState`
  recovery, bully leader election, or peer timeout/rejoin behavior changes in
  `GameNetworking` or `GameClient`.
- `tests/t_matchmaking_flow.nim` — End-to-end loopback test driving
  `MatchmakerServer` (`Matchmaker.nim`) and `GameNet` from `Searching` through
  NAT probing and UDP hole punching into `Playing`. Update whenever
  `MatchmakerMsg`, `MatchmakerServer`, handshake readiness, or initial leader
  selection changes.

## Documentation
Keep `README.md` (and relevant guides under `docs/user/` or `docs/dev/` when CLI
flags, setup steps, or scripts change) up to date whenever:
- The project's architecture, network protocols, session phases, or module
  roles/layout under `src/` change.
- Major gameplay or distributed-systems features are added to new or existing
  modules (e.g., core Bomberman mechanics in `GameSimulation`, dynamic leader
  election, fault recovery, or peer rejoin in `GameNetworking`).
- The project's overall scope or status changes (e.g., when it progresses beyond
  an initial prototype).
