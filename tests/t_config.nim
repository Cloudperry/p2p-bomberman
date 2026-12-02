## Minimal test for loading the repository's `config/game.toml` via `AppConfig`
## and `confutils`.

import std/[options, os]
import pkg/[confutils, unittest2]
import AppConfig

type
  SampleConfig = object
    host* {.name: "host", defaultValue: "0.0.0.0".}: string
    port* {.name: "port", defaultValue: 1.}: int
    probePort* {.name: "probePort", defaultValue: 1.}: int
    p2pPort* {.name: "p2pPort", defaultValue: 1.}: int

suite "TOML config loading":
  test "loads config/game.toml from repository config directory":
    let
      repoRoot = currentSourcePath().parentDir().parentDir()
      appBinDir = repoRoot / "bin"
      missingUserDir = repoRoot / "__nonexistent_xdg_config__"

    check findConfigFile("game.toml", missingUserDir, appBinDir) ==
      some(repoRoot / "config" / "game.toml")

    let cfg = SampleConfig.load(
      cmdLine = @[],
      printUsage = false,
      quitOnFailure = false,
      envVarsPrefix = "TEST_BOMBERMAN_CFG_NONE",
      secondarySources = proc(
        conf: SampleConfig,
        sources: auto,
      ) {.gcsafe, raises: [ConfigurationError].} =
        sources.loadTomlConfigSource("game.toml", none(InputFile), missingUserDir, appBinDir),
    )
    check:
      cfg.host == "127.0.0.1"
      cfg.port == 1999
      cfg.probePort == 0
      cfg.p2pPort == 0
