when not defined(cpu64):
  {.error: "This project requires a 64-bit target (sizeof(int) == 8).".}

--mm:orc
--define:nimPreviewDotLikeOps
--define:nimPreviewFloatRoundtrip
--define:nimStrictDelete

when defined(release) or defined(danger):
  --opt:speed
  --define:lto

# TODO: Linking imm32 on Windows (MinGW) should be handled upstream by imguin.
when defined(windows) and not defined(vcc):
  --passL:"-limm32"

# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
