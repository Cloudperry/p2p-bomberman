## Single-file game client containing TCP matchmaking (`MatchmakerProtocol`),
## P2P raw UDP ICE-style hole punching/sync (`PeerProtocol`), grid movement
## (`Input`), and Raylib rendering (`naylib` + `vmath`).

import std/[algorithm, monotimes, random, strformat, strutils, tables, times]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/[confutils, vmath]
import ./[MatchmakerProtocol, PeerProtocol, Input, RaylibConverters]

const
  WindowWidth = 960
  WindowHeight = 760
  WindowTitle = "P2P Bomberman Base"
  DefaultServerHost = "127.0.0.1"
  DefaultServerPort = 1999
  DefaultProbePort = 0
  DefaultP2pPort = 0

  GridCols = 13
  GridRows = 11
  TickInterval = 0.08
  KeepAliveInterval = 4.0
  ProbeRetryInterval = 0.25
  P2pKeepAliveInterval = 5.0
  ReconnectInterval = 2.0
  HolePunchInterval = 0.12
  InputResendInterval = 0.05
  TickFallbackTimeout = 0.50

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

  GamePhase = enum
    Searching
    HolePunching
    Playing

  ActionNames = enum
    MoveUp
    MoveDown
    MoveLeft
    MoveRight

  PeerStatus = object
    candidates: seq[EndpointAddr]
    activeAddr: EndpointAddr
    heardFromPeer: bool
    recvHandshake: bool
    ackHandshake: bool
    pingMs: float
    lastHeard: float

  Player = object
    id: int
    gridPos: IVec2
    color: ColorTuple

  GameState = ref object
    phase: GamePhase
    rng: Rand
    # Matchmaking (TCP + UDP NAT probe)
    serverHost: string
    serverIp: string
    serverPort: int
    probePort: int
    serverConn: TcpMatchConn
    readySent: bool
    searchingSince: float
    lastKeepAliveSent: float
    lastConnectAttempt: float
    probeToken: uint64
    probeConfirmed: bool
    lastProbeSent: float
    lastP2pKeepAlive: float

    # P2P raw UDP (PeerProtocol)
    peerSock: PeerSocket
    myId: int
    leaderId: int
    leaderOrder: seq[int]
    peers: Table[int, PeerStatus]
    lastPunchSent: float
    holePunchStartedAt: float

    # Grid simulation & lockstep state
    players: seq[Player]
    simTick: uint64
    sentLocalTick: bool
    tickAccum: float
    waitForInputsSince: float
    lastInputResend: float
    pendingMove: IVec2
    tickInputs: Table[uint64, Table[int, IVec2]]
    sentInputs: Table[uint64, IVec2]
    localChecksums: Table[uint64, uint64]

    # Input system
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

func isWalkable(cell: IVec2): bool =
  if cell.x <= 0 or cell.x >= GridCols - 1 or cell.y <= 0 or cell.y >= GridRows - 1:
    return false
  if cell.x mod 2 == 0 and cell.y mod 2 == 0:
    return false
  true

func spawnPosForPlayer(id: int): IVec2 =
  case id mod 4
  of 0: ivec2(1, 1)
  of 1: ivec2(GridCols - 2, GridRows - 2)
  of 2: ivec2(GridCols - 2, 1)
  else: ivec2(1, GridRows - 2)

proc makeActions(game: GameState): Actions[ActionNames] =
  {
    MoveUp: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(0, -1)
    ),
    MoveDown: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(0, 1)
    ),
    MoveLeft: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(-1, 0)
    ),
    MoveRight: BoolAction(boolFn: proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(1, 0)
    ),
  }.toTable

proc sendP2pProbe(game: GameState, nowSec: float) =
  game.lastProbeSent = nowSec
  game.peerSock.sendNatProbe(
    game.serverIp,
    game.probePort,
    ProbeRegister(token: game.probeToken),
  )

proc connectAndQueue(game: GameState, nowSec: float) =
  game.lastConnectAttempt = nowSec
  game.lastKeepAliveSent = nowSec
  game.lastP2pKeepAlive = nowSec
  game.probeToken = game.rng.rand(1'u64 .. uint64.high)
  game.probeConfirmed = false
  if game.serverConn != nil:
    game.serverConn.close()
    game.serverConn = nil
  try:
    game.serverConn = connectTcpMatchmaker(game.serverIp, game.serverPort)
    let localHost = game.serverConn.localHostIp()
    game.serverConn.sendMsg(FindGame(
      localHost: localHost,
      localPort: game.peerSock.boundPort,
      probeToken: game.probeToken,
    ))
    game.sendP2pProbe(nowSec)
  except CatchableError as e:
    echo fmt"[MM] TCP connect to {game.serverIp}:{game.serverPort} failed: {e.msg}"
    game.serverConn = nil

proc initGame(host: string, port: int, probePort: int, p2pPort: int): GameState =
  let
    nowSec = epochTime()
    peerSock = initPeerSocket(port = p2pPort)
    resolvedIp = resolveIpv4(host)
    actualProbePort = if probePort > 0: probePort else: port
    seed = getMonoTime().ticks xor int64(peerSock.boundPort)
  result = GameState(
    phase: Searching,
    rng: initRand(seed),
    serverHost: host,
    serverIp: resolvedIp,
    serverPort: port,
    probePort: actualProbePort,
    searchingSince: nowSec,
    peerSock: peerSock,
  )
  result.actions = makeActions(result)
  result.inputSystem = ReplaySystem[ActionNames](InputOnly(actions: result.actions))
  result.connectAndQueue(nowSec)
  echo fmt"[MM] Queued at matchmaker TCP {host} ({resolvedIp}):{port}, UDP probe :{actualProbePort} (local UDP :{result.peerSock.boundPort})"

proc toSyncStates(players: seq[Player]): seq[PlayerSyncState] =
  for p in players:
    result.add(PlayerSyncState(id: p.id, gridPos: p.gridPos))

proc currentChecksum(game: GameState): uint64 =
  computeStateChecksum(game.players.toSyncStates())

proc spawnPlayersFromPeers(game: GameState) =
  game.players.setLen(0)
  var ids = @[game.myId]
  for id in game.peers.keys:
    ids.add(id)
  ids.sort()
  for id in ids:
    game.players.add(Player(
      id: id,
      gridPos: spawnPosForPlayer(id),
      color: PlayerColors[id mod PlayerColors.len],
    ))

proc handshakedPeerCount(game: GameState): int =
  for status in game.peers.values:
    if status.recvHandshake and status.ackHandshake:
      inc result

proc allPeersHandshaked(game: GameState): bool =
  game.peers.len > 0 and game.handshakedPeerCount() == game.peers.len

proc averagePingMs(game: GameState): float =
  if game.peers.len == 0:
    return 0.0
  var total = 0.0
  for status in game.peers.values:
    total += status.pingMs
  total / game.peers.len.float

proc sendToPeerCandidates(ps: PeerSocket, status: PeerStatus, msg: PeerMsg) =
  ## Sends `msg` to the nominated active endpoint if known, or to all ICE candidates.
  if status.heardFromPeer and status.activeAddr.isValid():
    ps.sendPeerMsg(status.activeAddr, msg)
  else:
    for cand in status.candidates:
      ps.sendPeerMsg(cand, msg)

proc broadcastToPeers(game: GameState, msg: PeerMsg) =
  for status in game.peers.values:
    game.peerSock.sendPeerMsg(status.activeAddr, msg)

proc observePeerAddress(status: var PeerStatus, peerId: int, sender: EndpointAddr, nowSec: float) =
  status.lastHeard = nowSec
  if not status.heardFromPeer or status.activeAddr != sender:
    echo fmt"[NAT] Peer {peerId} nominated endpoint {sender.host}:{sender.port}"
    status.activeAddr = sender
  status.heardFromPeer = true
  if sender notin status.candidates:
    status.candidates.add(sender)

proc updateMatchmaking(game: GameState, nowSec: float) =
  if game.serverConn == nil or game.serverConn.closed:
    if game.serverConn != nil and game.serverConn.closed:
      echo fmt"[MM] Lost TCP connection to matchmaker (phase={game.phase}); retrying..."
      game.serverConn = nil
      game.probeConfirmed = false
      if game.phase == HolePunching:
        game.phase = Searching
        game.readySent = false
        game.peers.clear()
    if game.phase == Searching and nowSec - game.lastConnectAttempt >= ReconnectInterval:
      echo fmt"[MM] Reconnecting to matchmaker {game.serverHost}:{game.serverPort}..."
      game.connectAndQueue(nowSec)
    return

  for msg in game.serverConn.pollMsgs():
    case msg
    of KeepAlive:
      discard

    of ProbeAck(externalAddr):
      if not game.probeConfirmed:
        echo fmt"[NAT] External UDP endpoint confirmed by matchmaker: {externalAddr.host}:{externalAddr.port} (local=:{game.peerSock.boundPort})"
      game.probeConfirmed = true

    of MatchFound(yourId, leaderId, peers):
      game.myId = yourId
      game.leaderId = leaderId
      game.peers.clear()
      for ep in peers:
        if ep.id != game.myId:
          let cands = ep.candidateAddrs()
          let primary = if cands.len > 0: cands[0] else: ep.publicAddr
          game.peers[ep.id] = PeerStatus(
            candidates: cands,
            activeAddr: primary,
            lastHeard: nowSec,
          )
          var candStrs: seq[string]
          for c in cands:
            candStrs.add(fmt"{c.host}:{c.port}")
          let joinedCands = candStrs.join(", ")
          echo fmt"[NAT] Peer {ep.id} candidates: {joinedCands}"
      echo fmt"[MM] Match found: myId={game.myId}, peers={game.peers.len}"

    of StartHolePunch:
      game.phase = HolePunching
      game.holePunchStartedAt = nowSec
      game.lastPunchSent = 0.0
      echo fmt"[NAT] Starting ICE-style P2P hole punching (player={game.myId}, localPort={game.peerSock.boundPort})"

    of StartGame(startLeaderId, leaderOrder):
      game.leaderId = startLeaderId
      game.leaderOrder = leaderOrder
      game.spawnPlayersFromPeers()
      game.simTick = 0
      game.tickAccum = 0.0
      game.sentLocalTick = false
      game.phase = Playing
      let elapsed = nowSec - game.holePunchStartedAt
      echo fmt"[MM] Match started in {elapsed:.2f}s! player={game.myId}, leader={game.leaderId}, order={game.leaderOrder}"
      game.serverConn.close()
      game.serverConn = nil
      return

    of FindGame, LeaveQueue, PeerReady:
      discard

  if game.serverConn != nil and not game.serverConn.closed:
    if game.phase == Searching:
      if not game.probeConfirmed and nowSec - game.lastProbeSent >= ProbeRetryInterval:
        game.sendP2pProbe(nowSec)
      elif game.probeConfirmed and nowSec - game.lastP2pKeepAlive >= P2pKeepAliveInterval:
        game.lastP2pKeepAlive = nowSec
        game.peerSock.sendNatProbe(
          game.serverIp,
          game.probePort,
          ProbeKeepAlive(),
        )

    if nowSec - game.lastKeepAliveSent >= KeepAliveInterval:
      game.lastKeepAliveSent = nowSec
      game.serverConn.sendMsg(KeepAlive())

proc handlePeerPackets(game: GameState, nowSec: float) =
  for pkt in game.peerSock.pollPeerPackets():
    let sid = pkt.msg.senderId
    if sid in game.peers:
      game.peers[sid].observePeerAddress(sid, pkt.sender, nowSec)

    case pkt.msg
    of HolePunch:
      discard

    of Handshake(ack, timestamp):
      if sid in game.peers:
        if not ack:
          game.peers[sid].recvHandshake = true
          game.peerSock.sendPeerMsg(
            game.peers[sid].activeAddr,
            Handshake(
              senderId: game.myId,
              ack: true,
              timestamp: timestamp,
            ),
          )
        else:
          game.peers[sid].ackHandshake = true
          game.peers[sid].pingMs = max(0.0, (nowSec - timestamp) * 1000.0)

    of PeerInput(tick, moveDir, stateChecksum):
      if sid in game.peers:
        if tick >= game.simTick:
          if tick notin game.tickInputs:
            game.tickInputs[tick] = default(Table[int, IVec2])
          game.tickInputs[tick][sid] = moveDir

        if game.myId == game.leaderId and tick in game.localChecksums:
          if stateChecksum != game.localChecksums[tick]:
            game.broadcastToPeers(SyncState(
              senderId: game.myId,
              syncTick: game.simTick,
              players: game.players.toSyncStates(),
            ))

    of SyncState(syncTick, syncedPlayers):
      if game.myId != game.leaderId and syncTick >= game.simTick:
        for synced in syncedPlayers:
          for p in game.players.mitems:
            if p.id == synced.id:
              p.gridPos = synced.gridPos
        game.simTick = syncTick
        game.sentLocalTick = false

proc updateHolePunching(game: GameState, nowSec: float) =
  if nowSec - game.lastPunchSent >= HolePunchInterval:
    game.lastPunchSent = nowSec
    for status in game.peers.values:
      if not (status.recvHandshake and status.ackHandshake):
        for cand in status.candidates:
          game.peerSock.sendPeerMsg(cand, HolePunch(senderId: game.myId))
        game.peerSock.sendToPeerCandidates(
          status,
          Handshake(
            senderId: game.myId,
            ack: false,
            timestamp: nowSec,
          ),
        )

  if not game.readySent and game.allPeersHandshaked() and
      game.serverConn != nil and not game.serverConn.closed:
    game.readySent = true
    let avgPing = game.averagePingMs()
    echo fmt"[NAT] P2P handshakes complete (avgPing={avgPing:.1f}ms), sending PeerReady"
    game.serverConn.sendMsg(PeerReady(avgPingMs: avgPing))

proc allInputsReadyForCurrentTick(game: GameState): bool =
  if game.simTick notin game.tickInputs:
    return false
  let inputsForTick = game.tickInputs[game.simTick]
  if game.myId notin inputsForTick:
    return false
  for peerId in game.peers.keys:
    if peerId notin inputsForTick:
      return false
  true

proc advanceSimulationTick(game: GameState) =
  let inputsForTick = game.tickInputs.getOrDefault(game.simTick)
  for p in game.players.mitems:
    let delta = inputsForTick.getOrDefault(p.id, ivec2(0, 0))
    let candidate = p.gridPos + delta
    if candidate.isWalkable():
      p.gridPos = candidate

  game.localChecksums[game.simTick] = game.currentChecksum()
  if game.simTick >= 32:
    game.localChecksums.del(game.simTick - 32)
    game.sentInputs.del(game.simTick - 32)
  game.tickInputs.del(game.simTick)
  inc game.simTick
  game.sentLocalTick = false

proc updatePlaying(game: GameState, dt: float, nowSec: float) =
  game.inputSystem.addRecordingInputReader(
    ButtonActions,
    proc(k: KeyboardKey): bool =
      isKeyPressed(k),
    game.simTick,
    dt,
    false,
  )

  game.tickAccum += dt
  if not game.sentLocalTick and game.tickAccum >= TickInterval:
    game.tickAccum -= TickInterval
    let moveDir = game.pendingMove
    game.pendingMove = ivec2(0, 0)

    if game.simTick notin game.tickInputs:
      game.tickInputs[game.simTick] = default(Table[int, IVec2])
    game.tickInputs[game.simTick][game.myId] = moveDir
    game.sentInputs[game.simTick] = moveDir
    game.sentLocalTick = true
    game.waitForInputsSince = nowSec
    game.lastInputResend = nowSec

    game.broadcastToPeers(PeerInput(
      senderId: game.myId,
      tick: game.simTick,
      moveDir: moveDir,
      stateChecksum: game.currentChecksum(),
    ))

  if game.sentLocalTick:
    if game.allInputsReadyForCurrentTick() or
        (nowSec - game.waitForInputsSince >= TickFallbackTimeout):
      game.advanceSimulationTick()
    elif nowSec - game.lastInputResend >= InputResendInterval:
      game.lastInputResend = nowSec
      game.broadcastToPeers(PeerInput(
        senderId: game.myId,
        tick: game.simTick,
        moveDir: game.sentInputs.getOrDefault(game.simTick, ivec2(0, 0)),
        stateChecksum: game.currentChecksum(),
      ))

proc update(game: GameState, dt: float) =
  let nowSec = epochTime()
  game.handlePeerPackets(nowSec)
  case game.phase
  of Searching:
    game.updateMatchmaking(nowSec)
  of HolePunching:
    game.updateHolePunching(nowSec)
    game.updateMatchmaking(nowSec)
  of Playing:
    game.updatePlaying(dt, nowSec)

proc drawPlaying(game: GameState, winW, winH: int) =
  let
    topBar = 56
    usableW = winW - 32
    usableH = winH - topBar - 16
    tileSize = max(16, min(usableW div GridCols, usableH div GridRows))
    boardW = tileSize * GridCols
    boardH = tileSize * GridRows
    originX = (winW - boardW) div 2
    originY = topBar + (winH - topBar - boardH) div 2

  let header = fmt"Player {game.myId} | Leader {game.leaderId} | Tick {game.simTick} | UDP:{game.peerSock.boundPort} | WASD/Arrows: Move"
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
  for p in game.players:
    let
      px = originX + p.gridPos.x.int * tileSize + pad
      py = originY + p.gridPos.y.int * tileSize + pad
      sqSize = tileSize - 1 - pad * 2
    drawRectangle(px, py, sqSize, sqSize, p.color)
    let tag = if p.id == game.leaderId: fmt"P{p.id}*" else: fmt"P{p.id}"
    drawText(tag, px + 4, py + 4, 16, RayWhite)

proc draw(game: GameState) =
  let
    winW = getScreenWidth().int
    winH = getScreenHeight().int
    bgColor: ColorTuple = (24, 28, 34)
  clearBackground(bgColor)

  case game.phase
  of Searching:
    let
      elapsed = int(epochTime() - game.searchingSince)
      status =
        if game.serverConn == nil or game.serverConn.closed:
          "Reconnecting to"
        else:
          "Searching for match at"
      msg = fmt"{status} {game.serverHost}:{game.serverPort} (local UDP :{game.peerSock.boundPort}, {elapsed}s)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of HolePunching:
    let
      readyCount = game.handshakedPeerCount()
      noun = if game.peers.len == 1: "peer" else: "peers"
      msg = fmt"Player {game.myId}: NAT hole punching & P2P handshake ({readyCount}/{game.peers.len} {noun} ready)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of Playing:
    game.drawPlaying(winW, winH)

proc main() =
  let cfg = GameConfig.load(copyrightBanner = WindowTitle)
  setConfigFlags(flags(Msaa4xHint, WindowResizable))
  initWindow(WindowWidth, WindowHeight, WindowTitle)
  defer:
    closeWindow()
  setTargetFPS(60)

  var game = initGame(cfg.host, cfg.port, cfg.probePort, cfg.p2pPort)
  defer:
    game.inputSystem.deinit()
    game.peerSock.close()
    if game.serverConn != nil:
      game.serverConn.close()

  while not windowShouldClose():
    game.update(getFrameTime().float)
    drawing:
      game.draw()

when isMainModule:
  main()
