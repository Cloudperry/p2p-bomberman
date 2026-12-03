## Desktop game client with CLI configuration (`confutils`), keyboard input
## (`Input`), Raylib rendering (`naylib` + `vmath`), Dear ImGui matchmaking UI
## (`imguin` + `RlImGui`), and main loop driving `GameNetworking` and `GameSimulation`.

import std/[hashes, options, strformat, tables]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/[chronicles, confutils, vmath]
import pkg/imguin/[cimgui, simple]
import ./[AppConfig, GameSimulation, GameNetworking, Input, RaylibConverters]
import ./external/RlImGui

const
  WindowWidth = 960
  WindowHeight = 760
  WindowTitle = "P2P Bomberman"
  ClientConfigFile = "game.toml"
  DefaultServerHost = "127.0.0.1"
  DefaultServerPort = 1999
  DefaultP2pPort = 0
  LocalInputHistorySize = 1024 ## ~82s at 12.5 Hz, sized for future batched replay disk writes.
  GameOverDuration = 3.0

  PlayerColors: array[4, ColorTuple] = [
    (66, 158, 245),
    (240, 128, 64),
    (92, 204, 118),
    (204, 102, 214),
  ]

type
  GameConfig = object
    configFile* {.
      abbr: "c",
      name: "configFile",
      desc: "Path to TOML configuration file"
    .}: Option[InputFile]
    servers* {.
      abbr: "s",
      name: "servers",
      desc: "Matchmaker server in priority order (host[:port], repeatable)"
    .}: seq[string]
    p2pPort* {.
      abbr: "P",
      name: "p2pPort",
      defaultValue: DefaultP2pPort,
      desc: "Local UDP port for P2P gameplay (0 = system chosen)"
    .}: int

  GameClientState = object
    sim: GameSim
    net: GameNet
    selectedLobbySize: cint
    inputHistory: ReplayBuffer[LocalInputHistorySize, ActionNames]
    winnerId: Option[int]
    gameOverRemaining: float

const
  buttonActions: InputsToActions[ActionNames, KeyboardKey] = {
    KeyboardKey.W: MoveUp,
    KeyboardKey.Up: MoveUp,
    KeyboardKey.S: MoveDown,
    KeyboardKey.Down: MoveDown,
    KeyboardKey.A: MoveLeft,
    KeyboardKey.Left: MoveLeft,
    KeyboardKey.D: MoveRight,
    KeyboardKey.Right: MoveRight,
    KeyboardKey.Space: DropBomb,
  }.toTable

proc resolveMatchmakerTargets(cfg: GameConfig): seq[MatchmakerTarget] =
  if cfg.servers.len > 0:
    for entry in cfg.servers:
      result.add(parseMatchmakerTarget(entry, DefaultServerPort))
  else:
    result.add(initMatchmakerTarget(DefaultServerHost, DefaultServerPort))

proc initGameClient(
  servers: openArray[MatchmakerTarget],
  p2pPort: int,
): GameClientState =
  GameClientState(
    net: initGameNet(servers, p2pPort),
    selectedLobbySize: MinLobbySize.cint,
    winnerId: none(int),
  )

proc deinit(client: var GameClientState) =
  client.net.close()

proc update(client: var GameClientState, dt: float) =
  if client.winnerId.isSome:
    client.gameOverRemaining -= dt
    if client.gameOverRemaining <= 0.0:
      client.net.returnToIdle()
      client.sim = GameSim()
      client.inputHistory.clear()
      client.winnerId = none(int)
      client.gameOverRemaining = 0.0
    return

  var frameData = FrameData()

  # Collect local inputs for this render frame
  if client.net.phase == Playing and not igGetIO().WantCaptureKeyboard:
    if isKeyPressed(KeyboardKey.F1):
      client.net.dropHalfOutboundInputs = not client.net.dropHalfOutboundInputs
      warn "Toggled debug 50% outbound input drop", topics = "sync",
        enabled = client.net.dropHalfOutboundInputs
    actions.mapInputsToActionsAndStore(
      frameData.pendingInputs,
      buttonActions,
      proc(k: KeyboardKey): bool =
        isKeyPressed(k),
    )

  # Run networking and react to events from peers
  for event in client.net.updateNetwork(
    client.sim.simTick,
    hash(client.sim),
    frameData.pendingInputs,
    dt,
  ):
    case event
    of MatchStarted(playerIds):
      client.inputHistory.clear()
      client.sim.initSimulation(playerIds)
      client.winnerId = none(int)
      client.gameOverRemaining = 0.0
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of PeerExpired(peerId):
      client.sim.killPlayer(peerId)
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of StateSynced(syncedSim):
      # Set game state to state received from leader
      client.sim = syncedSim
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of SyncRequested:
      client.net.broadcastSyncState(client.sim)
    of TickReady(inputsForTick):
      # Record committed local tick inputs into the replay ring buffer and step simulation
      client.inputHistory.push(inputsForTick.getOrDefault(client.net.myId))
      client.sim.stepTick(frameData, inputsForTick)
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))

  if client.net.phase == Playing:
    client.winnerId = client.sim.winnerId()
    if client.winnerId.isSome:
      client.gameOverRemaining = GameOverDuration

proc drawPlaying(client: GameClientState, winW, winH: int) =
  var playerAlive = false
  for player in client.sim.players:
    if player.id == client.net.myId:
      playerAlive = player.isAlive

  let
    topBar = 64
    usableW = winW - 32
    usableH = winH - topBar - 16
    tileSize = max(16, min(usableW div GridCols, usableH div GridRows))
    boardW = tileSize * GridCols
    boardH = tileSize * GridRows
    originX = (winW - boardW) div 2
    originY = topBar + (winH - topBar - boardH) div 2

  let
    role = if playerAlive: fmt"Player {client.net.myId}" else: fmt"Spectating (P{client.net.myId} eliminated)"
    header = fmt"{role} | Leader {client.net.leaderId} | Tick {client.sim.simTick} | UDP:{client.net.peerSock.boundPort} | WASD/Arrows: Move, Space: Bomb"
    dropStatus = if client.net.dropHalfOutboundInputs: "ON" else: "OFF"
    dropColor: ColorTuple =
      if client.net.dropHalfOutboundInputs: (255, 110, 90) else: (160, 165, 175)
  drawText(header, 16, 14, 20, RayWhite)
  drawText(fmt"F1: Drop 50% outbound inputs [{dropStatus}]", 16, 38, 16, dropColor)

  for y in 0 ..< GridRows:
    for x in 0 ..< GridCols:
      let
        px = originX + x * tileSize
        py = originY + y * tileSize
        cellColor: ColorTuple =
          if not isWalkable(ivec2(x, y)):
            (90, 90, 115)
          elif (x + y) mod 2 == 0:
            (38, 43, 52)
          else:
            (44, 50, 60)
      drawRectangle(px, py, tileSize - 1, tileSize - 1, cellColor)

  for bomb in client.sim.bombs:
    let
      px = originX + bomb.gridPos.x.int * tileSize
      py = originY + bomb.gridPos.y.int * tileSize
      bombSize = max(8, tileSize div 2)
    drawRectangle(
      px + (tileSize - bombSize) div 2,
      py + (tileSize - bombSize) div 2,
      bombSize,
      bombSize,
      (255, 0, 0),
    )

  for explosion in client.sim.explosions:
    for cell in explosion.cells:
      let
        px = originX + cell.x.int * tileSize
        py = originY + cell.y.int * tileSize
        flamePad = max(2, tileSize div 5)
      drawRectangle(
        px + flamePad,
        py + flamePad,
        tileSize - flamePad * 2 - 1,
        tileSize - flamePad * 2 - 1,
        (245, 128, 42),
      )

  let pad = max(4, tileSize div 6)
  for p in client.sim.players:
    let
      px = originX + p.gridPos.x.int * tileSize + pad
      py = originY + p.gridPos.y.int * tileSize + pad
      sqSize = tileSize - 1 - pad * 2
      color = if p.isAlive: PlayerColors[p.id mod PlayerColors.len] else: (104, 108, 116)
    drawRectangle(px, py, sqSize, sqSize, color)
    let tag =
      if not p.isAlive: fmt"P{p.id} OUT"
      elif p.id == client.net.leaderId: fmt"P{p.id}*"
      else: fmt"P{p.id}"
    drawText(tag, px + 4, py + 4, 16, RayWhite)

  if client.winnerId.isSome:
    drawText(
      fmt"Player {client.winnerId.get} wins!",
      winW div 2 - 100,
      winH div 2,
      36,
      RayWhite,
    )

proc drawMatchmakingUi(client: var GameClientState, winW, winH: int) =
  let
    center = ImVec2_c(x: winW.cfloat * 0.5'f32, y: winH.cfloat * 0.5'f32)
    pivot = ImVec2_c(x: 0.5'f32, y: 0.5'f32)
    winFlags = (ord(ImGui_WindowFlags_AlwaysAutoResize) or ord(ImGui_WindowFlags_NoCollapse)).ImGuiWindowFlags
  igSetNextWindowPos(center, ord(ImGui_Cond_Always).ImGuiCond, pivot)

  if igBegin("Matchmaking", nil, winFlags):
    let
      target = client.net.servers[client.net.serverIdx]
      serverInfo =
        if client.net.servers.len > 1:
          fmt"Server ({client.net.serverIdx + 1}/{client.net.servers.len}): {target.host}:{target.endpoint.port}"
        else:
          fmt"Server: {target.host}:{target.endpoint.port}"
      udpInfo = fmt"Local UDP port: {client.net.peerSock.boundPort}"
    igText("%s", serverInfo.cstring)
    igText("%s", udpInfo.cstring)
    igSeparator()
    igSpacing()

    case client.net.phase
    of Idle:
      igText("%s", "Status: Idle".cstring)
      igSpacing()
      igSetNextItemWidth(220)
      igSliderInt(
        "Lobby size",
        addr client.selectedLobbySize,
        MinLobbySize.cint,
        MaxLobbySize.cint,
        "%d players",
        ord(ImGui_SliderFlags_AlwaysClamp).ImGuiSliderFlags,
      )
      igSpacing()
      if igButton("Find game", ImVec2_c(x: 220, y: 36)):
        client.net.startMatchmaking(client.selectedLobbySize.int)

    of Searching:
      let
        elapsed = int(monotonicNowSec() - client.net.searchingSince)
        connStatus =
          if client.net.serverConn == nil or client.net.serverConn.closed:
            "Reconnecting to matchmaker..."
          else:
            "Searching for match..."
        probeStatus = if client.net.probeConfirmed: "Confirmed" else: "Probing..."
        statusLine = fmt"Status: {connStatus} ({elapsed}s)"
        lobbyLine = fmt"Lobby size: {client.net.lobbySize} players"
        probeLine = fmt"NAT probe: {probeStatus}"
      igText("%s", statusLine.cstring)
      igText("%s", lobbyLine.cstring)
      igText("%s", probeLine.cstring)
      igSpacing()
      if igButton("Leave queue", ImVec2_c(x: 220, y: 36)):
        client.net.leaveQueue()

    of HolePunching:
      let
        readyCount = client.net.handshakedPeerCount()
        noun = if client.net.peers.len == 1: "peer" else: "peers"
        statusLine = fmt"Player {client.net.myId}: NAT hole punching & P2P handshake ({readyCount}/{client.net.peers.len} {noun} ready)..."
      igText("%s", statusLine.cstring)

    of Playing:
      discard

  igEnd()

proc draw(client: var GameClientState) =
  let
    winW = getScreenWidth().int
    winH = getScreenHeight().int
    bgColor: ColorTuple = (24, 28, 34)
  clearBackground(bgColor)

  if client.net.phase == Playing:
    client.drawPlaying(winW, winH)

  rlImGuiBegin()
  if client.net.phase != Playing:
    client.drawMatchmakingUi(winW, winH)
  rlImGuiEnd()

proc main() =
  let
    cfg = GameConfig.load(
      copyrightBanner = WindowTitle,
      secondarySources = proc(
        conf: GameConfig,
        sources: auto,
      ) {.gcsafe, raises: [ConfigurationError].} =
        sources.loadTomlConfigSource(ClientConfigFile, conf.configFile),
    )
    targets = resolveMatchmakerTargets(cfg)

  setConfigFlags(flags(Msaa4xHint, WindowResizable))
  initWindow(WindowWidth, WindowHeight, WindowTitle)
  defer:
    closeWindow()
  setTargetFPS(60)

  rlImGuiSetup(true)
  defer:
    rlImGuiShutdown()
  igGetIO().IniFilename = nil

  var client = initGameClient(targets, cfg.p2pPort)
  defer:
    client.deinit()

  # TODO: On Windows, dragging the title bar or resizing the window enters Win32's
  # modal move/size loop and pauses `windowShouldClose()` until released. Because
  # `GameNetworking` runs on the UI thread, holding a drag/resize past
  # `TickFallbackTimeout` stalls lockstep input delivery and causes desync. Move
  # networking/simulation off the UI thread (or decouple tick pumping) later.
  while not windowShouldClose():
    client.update(getFrameTime().float)
    drawing:
      client.draw()

when isMainModule:
  main()
