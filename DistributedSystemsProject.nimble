# Package
version = "0.1.0"
author = "Roni Hokkanen"
description = "P2P Bomberman base project with TCP matchmaking, raw UDP P2P, vmath, and Raylib"
license = "MIT"

srcDir = "src"
binDir = "bin"
skipDirs = @["nimcache", "logs"]
namedBin["GameClient"] = "bomberman-game"
namedBin["Matchmaker"] = "bomberman-matchmaker"
backend = "c"

# Dependencies
requires "nim >= 2.4.0"
requires "https://github.com/Paycei/naylib"
requires "https://github.com/dinau/imguin"
requires "https://github.com/treeform/vmath"
requires "https://github.com/treeform/flatty#9c3f14cc287890b742196b4f0f74f0b9faab29cb"
requires "https://github.com/status-im/nim-confutils"
requires "https://github.com/status-im/nim-toml-serialization"
requires "https://github.com/status-im/nim-chronicles"
requires "https://github.com/status-im/nim-unittest2"
requires "regex >= 0.27.0"

task gendocs, "Generate documentation for the source modules":
  exec "nimble doc --project --index:on --outdir:docs/generated src/GameClient.nim"

task testMatchmakerScalability, "Run the headless matchmaker scalability load test":
  exec "nim c -r tests/t_matchmaker_scalability.nim"
