## Desktop game client with CLI configuration (`confutils`), keyboard input
## (`Input`), Raylib rendering (`naylib` + `vmath`), and main loop driving
## `GameNetworking` and `GameSimulation`.

import std/[strformat, tables, times]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/[confutils, vmath]
import ./[GameSimulation, GameNetworking, Input, RaylibConverters]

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

  GameClientState = ref object
    sim: GameSim
    net: GameNet
    pendingMove: IVec2
    actions: Actions[ActionNames]
    inputSystem: ReplaySystem[ActionNames]

const
  ButtonActions: InputsToActions[ActionNames, KeyboardKey] = {
    KeyboardKey.W: MoveUp,
    KeyboardKey.Up: MoveUp,
    KeyboardKey.S: MoveDown,
    KeyboardKey.Down: MoveDown,
    KeyboardKey.A: MoveLeft,
    KeyboardKey.Left: MoveLeft,
    KeyboardKey.D: MoveRight,
    KeyboardKey.Right: MoveRight,
  }.toTable

proc makeActions(client: GameClientState): Actions[ActionNames] =
  {
    MoveUp: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: client.pendingMove = ivec2(0, -1)
    ),
    MoveDown: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: client.pendingMove = ivec2(0, 1)
    ),
    MoveLeft: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: client.pendingMove = ivec2(-1, 0)
    ),
    MoveRight: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: client.pendingMove = ivec2(1, 0)
    ),
  }.toTable

proc initGameClient(host: string, port: int, probePort: int, p2pPort: int): GameClientState =
  result = GameClientState(
    net: initGameNet(host, port, probePort, p2pPort),
  )
  result.actions = makeActions(result)
  result.inputSystem = InputOnly(actions: result.actions)

proc deinit(client: GameClientState) =
  client.inputSystem.deinit()
  client.net.close()

proc update(client: GameClientState, dt: float) =
  if client.net.phase == Playing:
    client.inputSystem.addRecordingInputReader(
      ButtonActions,
      proc(k: KeyboardKey): bool =
        isKeyPressed(k),
      client.sim.simTick,
      dt,
      false,
    )
  client.net.updateNetwork(client.sim, client.pendingMove, dt)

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

proc draw(client: GameClientState) =
  let
    winW = getScreenWidth().int
    winH = getScreenHeight().int
    bgColor: ColorTuple = (24, 28, 34)
  clearBackground(bgColor)

  case client.net.phase
  of Searching:
    let
      elapsed = int(epochTime() - client.net.searchingSince)
      status =
        if client.net.serverConn == nil or client.net.serverConn.closed:
          "Reconnecting to"
        else:
          "Searching for match at"
      msg = fmt"{status} {client.net.serverHost}:{client.net.serverPort} (local UDP :{client.net.peerSock.boundPort}, {elapsed}s)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of HolePunching:
    let
      readyCount = client.net.handshakedPeerCount()
      noun = if client.net.peers.len == 1: "peer" else: "peers"
      msg = fmt"Player {client.net.myId}: NAT hole punching & P2P handshake ({readyCount}/{client.net.peers.len} {noun} ready)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of Playing:
    client.drawPlaying(winW, winH)

proc main() =
  let cfg = GameConfig.load(copyrightBanner = WindowTitle)
  setConfigFlags(flags(Msaa4xHint, WindowResizable))
  initWindow(WindowWidth, WindowHeight, WindowTitle)
  defer:
    closeWindow()
  setTargetFPS(60)

  var client = initGameClient(cfg.host, cfg.port, cfg.probePort, cfg.p2pPort)
  defer:
    client.deinit()

  while not windowShouldClose():
    client.update(getFrameTime().float)
    drawing:
      client.draw()

when isMainModule:
  main()
