# Package
version = "0.1.0"
author = "Roni Hokkanen"
description = "P2P Bomberman base project with Netty matchmaking, raw UDP P2P, vmath, and Raylib"
license = "MIT"

srcDir = "src"
binDir = "bin"
namedBin["Game"] = "distributed-systems"
namedBin["Matchmaker"] = "matchmaker"
backend = "c"

# Dependencies
requires "nim >= 2.0.0"
requires "https://github.com/Paycei/naylib"
requires "https://github.com/treeform/vmath"
requires "https://github.com/treeform/netty"
requires "https://github.com/treeform/flatty"
requires "https://github.com/status-im/nim-confutils"

task gendocs, "Generate documentation for the source modules":
  exec "nim doc --project --index:on --outdir:docs/generated src/Game.nim"
