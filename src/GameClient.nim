## Desktop game client with CLI configuration (`confutils`), keyboard input
## (`Input`), Raylib rendering (`naylib` + `vmath`), Dear ImGui matchmaking UI
## (`imguin` + `RlImGui`), and main loop driving `GameNetworking` and `GameSimulation`.

import std/[strformat, tables]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/[confutils, vmath]
import pkg/imguin/[cimgui, simple]
import ./[GameSimulation, GameNetworking, Input, RaylibConverters, RlImGui]

const
  WindowWidth = 960
  WindowHeight = 760
  WindowTitle = "P2P Bomberman Base"
  DefaultServerHost = "127.0.0.1"
  DefaultServerPort = 1999
  DefaultProbePort = 0
  DefaultP2pPort = 0

  PlayerColors: array[4, ColorTuple] = [
    (66, 158, 245),
    (240, 128, 64),
    (92, 204, 118),
    (204, 102, 214),
  ]

type
  GameConfig = object
    host* {.
      abbr: "H",
      name: "host",
      defaultValue: DefaultServerHost,
      desc: "Matchmaker server IP or hostname to connect to"
    .}: string
    port* {.
      abbr: "p",
      name: "port",
      defaultValue: DefaultServerPort,
      desc: "Matchmaker server TCP port"
    .}: int
    probePort* {.
      abbr: "u",
      name: "probePort",
      defaultValue: DefaultProbePort,
      desc: "Matchmaker server UDP NAT-probe port (0 = same as --port)"
    .}: int
    p2pPort* {.
      abbr: "P",
      name: "p2pPort",
      defaultValue: DefaultP2pPort,
      desc: "Local UDP port for P2P gameplay (0 = system chosen)"
    .}: int

  ActionNames = enum
    MoveUp
    MoveDown
    MoveLeft
    MoveRight

  GameClientState = object
    sim: GameSim
    net: GameNet
    selectedLobbySize: cint
    pendingMove: IVec2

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
  }.toTable

  actions: Actions[ActionNames, IVec2] = {
    MoveUp: Action[IVec2](BoolAction(boolFn: proc(move: var IVec2, pressed: bool) =
      if pressed: move = ivec2(0, -1)
    )),
    MoveDown: Action[IVec2](BoolAction(boolFn: proc(move: var IVec2, pressed: bool) =
      if pressed: move = ivec2(0, 1)
    )),
    MoveLeft: Action[IVec2](BoolAction(boolFn: proc(move: var IVec2, pressed: bool) =
      if pressed: move = ivec2(-1, 0)
    )),
    MoveRight: Action[IVec2](BoolAction(boolFn: proc(move: var IVec2, pressed: bool) =
      if pressed: move = ivec2(1, 0)
    )),
  }.toTable

proc initGameClient(host: string, port: int, probePort: int, p2pPort: int): GameClientState =
  GameClientState(
    net: initGameNet(host, port, probePort, p2pPort),
    selectedLobbySize: MinLobbySize.cint,
  )

proc deinit(client: var GameClientState) =
  client.net.close()

proc update(client: var GameClientState, dt: float) =
  # Collect inputs if in game
  if client.net.phase == Playing and not igGetIO().WantCaptureKeyboard:
    var inputs: TickInputs[ActionNames]
    actions.mapInputsToActionsAndStore(
      inputs,
      buttonActions,
      proc(k: KeyboardKey): bool =
        isKeyPressed(k),
    )
    actions.play(client.pendingMove, inputs)

  # Run networking and react to events from peers
  for event in client.net.updateNetwork(
    client.sim.simTick,
    client.sim.currentChecksum(),
    client.pendingMove,
    dt,
  ):
    case event
    of MatchStarted(playerIds):
      client.sim.initSimulation(playerIds)
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())
    of StateSynced(syncedSim):
      # Set game state to state received from leader
      client.sim = syncedSim
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())
    of SyncRequested:
      client.net.broadcastSyncState(client.sim)
    of TickReady(inputsForTick):
      # Run game simulation based on own inputs and inputs from other clients
      client.sim.stepTick(inputsForTick)
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())

proc drawPlaying(client: GameClientState, winW, winH: int) =
  let
    topBar = 56
    usableW = winW - 32
    usableH = winH - topBar - 16
    tileSize = max(16, min(usableW div GridCols, usableH div GridRows))
    boardW = tileSize * GridCols
    boardH = tileSize * GridRows
    originX = (winW - boardW) div 2
    originY = topBar + (winH - topBar - boardH) div 2

  let header = fmt"Player {client.net.myId} | Leader {client.net.leaderId} | Tick {client.sim.simTick} | UDP:{client.net.peerSock.boundPort} | WASD/Arrows: Move"
  drawText(header, 16, 16, 20, RayWhite)

  for y in 0 ..< GridRows:
    for x in 0 ..< GridCols:
      let
        px = originX + x * tileSize
        py = originY + y * tileSize
        cellColor: ColorTuple =
          if not isWalkable(ivec2(x, y)):
            (58, 64, 76)
          elif (x + y) mod 2 == 0:
            (38, 43, 52)
          else:
            (44, 50, 60)
      drawRectangle(px, py, tileSize - 1, tileSize - 1, cellColor)

  let pad = max(4, tileSize div 6)
  for p in client.sim.players:
    let
      px = originX + p.gridPos.x.int * tileSize + pad
      py = originY + p.gridPos.y.int * tileSize + pad
      sqSize = tileSize - 1 - pad * 2
      color = PlayerColors[p.id mod PlayerColors.len]
    drawRectangle(px, py, sqSize, sqSize, color)
    let tag = if p.id == client.net.leaderId: fmt"P{p.id}*" else: fmt"P{p.id}"
    drawText(tag, px + 4, py + 4, 16, RayWhite)

proc drawMatchmakingUi(client: var GameClientState, winW, winH: int) =
  let
    center = ImVec2_c(x: winW.cfloat * 0.5'f32, y: winH.cfloat * 0.5'f32)
    pivot = ImVec2_c(x: 0.5'f32, y: 0.5'f32)
    winFlags = (ord(ImGui_WindowFlags_AlwaysAutoResize) or ord(ImGui_WindowFlags_NoCollapse)).ImGuiWindowFlags
  igSetNextWindowPos(center, ord(ImGui_Cond_Always).ImGuiCond, pivot)

  if igBegin("Matchmaking", nil, winFlags):
    let
      serverInfo = fmt"Server: {client.net.serverHost}:{client.net.serverPort}"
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
  let cfg = GameConfig.load(copyrightBanner = WindowTitle)
  setConfigFlags(flags(Msaa4xHint, WindowResizable))
  initWindow(WindowWidth, WindowHeight, WindowTitle)
  defer:
    closeWindow()
  setTargetFPS(60)

  rlImGuiSetup(true)
  defer:
    rlImGuiShutdown()
  igGetIO().IniFilename = nil

  var client = initGameClient(cfg.host, cfg.port, cfg.probePort, cfg.p2pPort)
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
