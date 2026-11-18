--mm:orc
--define:nimPreviewDotLikeOps
--define:nimPreviewFloatRoundtrip
--define:nimStrictDelete

when defined(release) or defined(danger):
  --opt:speed
  --define:lto
