## Shared TOML configuration file discovery and `confutils` secondary-source
## loading for both `bomberman-game` and `bomberman-matchmaker`.
##
## Lookup order when `--configFile` is not explicitly provided:
## 1. User config directory (`$XDG_CONFIG_HOME/p2p-bomberman/<fileName>`,
##    falling back to `~/.config/p2p-bomberman/<fileName>` on POSIX or
##    `%APPDATA%\p2p-bomberman\<fileName>` on Windows).
## 2. Repository / self-contained release layout one directory above the
##    executable (`<exeDir>/../config/<fileName>`).

import std/[options, os]
import pkg/[chronicles, confutils]
import pkg/confutils/toml/defs

export defs, Toml

const
  ConfigAppDir* = "p2p-bomberman"

proc logLoadedConfig(path: string) {.gcsafe, raises: [].} =
  info "Loaded config file", topics = "cfg", path

proc findConfigFile*(
  fileName: string,
  userConfigDir = "",
  appDir = "",
): Option[string] {.gcsafe, raises: [].} =
  ## Resolves the first existing config file matching `fileName` by checking
  ## the OS user config directory first and then `<appDir>/../config/`.
  let resolvedUserDir =
    if userConfigDir.len > 0:
      userConfigDir
    else:
      try:
        getConfigDir()
      except OSError:
        ""
  if resolvedUserDir.len > 0:
    let userPath = resolvedUserDir / ConfigAppDir / fileName
    if fileExists(userPath):
      return some(userPath)

  let resolvedAppDir =
    if appDir.len > 0:
      appDir
    else:
      try:
        getAppDir()
      except OSError:
        ""
  if resolvedAppDir.len > 0:
    let bundledPath = resolvedAppDir.parentDir() / "config" / fileName
    if fileExists(bundledPath):
      return some(bundledPath)

  none(string)

proc loadTomlConfigSource*(
  sources: auto,
  fileName: string,
  explicitPath: Option[InputFile] = none(InputFile),
  userConfigDir = "",
  appDir = "",
) {.gcsafe, raises: [ConfigurationError].} =
  ## Registers either an explicit `--configFile` or the first discovered
  ## default TOML file as a `confutils` secondary source.
  if explicitPath.isSome:
    let path = explicitPath.get()
    sources.addConfigFile(Toml, path)
    logLoadedConfig($path)
    return

  let discovered = findConfigFile(fileName, userConfigDir, appDir)
  if discovered.isSome:
    let path = discovered.get()
    sources.addConfigFile(Toml, InputFile(path))
    logLoadedConfig(path)
