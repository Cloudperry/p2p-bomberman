## Single-file game client containing matchmaking (`netty`), P2P raw UDP
## hole punching/sync (`PeerProtocol`), grid movement (`Input`), and Raylib
## rendering (`naylib` + `vmath`).

import std/[monotimes, random, strformat, tables, times]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/[confutils, netty, vmath]
import ./[ClientServerProtocol, PeerProtocol, Input, RaylibConverters]

const
  WindowWidth = 960
  WindowHeight = 760
  WindowTitle = "P2P Bomberman Base"
  DefaultServerHost = "127.0.0.1"
  DefaultServerPort = 1999
  DefaultP2pPort = 0

  GridCols = 13
  GridRows = 11
  TickInterval = 0.08
  KeepAliveInterval = 2.0
  ProbeRetryInterval = 0.25
  P2pKeepAliveInterval = 5.0
  ReconnectInterval = 2.0
  HolePunchInterval = 0.10
  PortScanDelaySec = 1.5
  PortScanInterval = 0.25
  HolePunchLogInterval = 2.0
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
      desc: "Matchmaker server port"
    .}: int
    p2pPort* {.
      abbr: "P",
      name: "p2pPort",
      defaultValue: DefaultP2pPort,
      desc: "Local UDP port for P2P gameplay (0 = system chosen)"
    .}: int

  GamePhase = enum
    gpSearching
    gpHolePunching
    gpPlaying

  ActionNames = enum
    MoveUp
    MoveDown
    MoveLeft
    MoveRight

  PeerStatus = object
    endpoint: PeerEndpoint
    rawEndpoint: PeerEndpoint
    heardFromPeer: bool
    recvHandshake: bool
    ackHandshake: bool
    pingMs: float
    lastHeard: float
    punchesSent: int
    handshakesSent: int
    handshakeRecv: int
    handshakeAckRecv: int
    lastSendError: string

  Player = object
    id: int
    gridPos: IVec2
    color: ColorTuple

  GameState = ref object
    phase: GamePhase
    rng: Rand
    # Matchmaking (treeform/netty)
    serverHost: string
    serverIp: string
    serverPort: int
    nettyClient: Reactor
    serverConn: Connection
    readySent: bool
    searchingSince: float
    lastKeepAliveSent: float
    lastConnectAttempt: float
    probeToken: uint64
    probeConnId: uint32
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
    lastHolePunchLog: float
    lastPortScanSent: float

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

    # Input system (from nim-fps-game/src/Input.nim)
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
    MoveUp: initBoolAction(proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(0, -1)
    ),
    MoveDown: initBoolAction(proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(0, 1)
    ),
    MoveLeft: initBoolAction(proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(-1, 0)
    ),
    MoveRight: initBoolAction(proc(pressed: bool) =
      if pressed: game.pendingMove = ivec2(1, 0)
    ),
  }.toTable

proc sendP2pProbe(game: GameState, nowSec: float) =
  game.lastProbeSent = nowSec
  let payload = ClientServerMsg(
    kind: csRegisterP2p,
    regToken: game.probeToken,
    localP2pPort: game.peerSock.boundPort,
  ).encode()
  let packet = encodeNettySinglePart(game.probeConnId, payload)
  let err = game.peerSock.sendRawUdp(game.serverIp, game.serverPort, packet)
  if err.len > 0:
    echo fmt"[NAT] P2P probe send error to {game.serverIp}:{game.serverPort}: {err}"

proc connectAndQueue(game: GameState, nowSec: float) =
  game.lastConnectAttempt = nowSec
  game.lastKeepAliveSent = nowSec
  game.lastP2pKeepAlive = nowSec
  game.probeToken = game.rng.rand(1'u64 .. uint64.high)
  game.probeConnId = game.rng.rand(1'u32 .. uint32.high)
  game.probeConfirmed = false
  game.serverConn = game.nettyClient.connect(game.serverIp, game.serverPort)
  game.nettyClient.sendMsg(game.serverConn, ClientServerMsg(
    kind: csFindGame,
    p2pPort: game.peerSock.boundPort,
    probeToken: game.probeToken,
  ))
  game.sendP2pProbe(nowSec)

proc initGame(host: string, port: int, p2pPort: int): GameState =
  let nowSec = epochTime()
  let peerSock = initPeerSocket(port = p2pPort)
  let resolvedIp = resolveIpv4(host)
  let seed = getMonoTime().ticks xor int64(peerSock.boundPort)
  result = GameState(
    phase: gpSearching,
    rng: initRand(seed),
    serverHost: host,
    serverIp: resolvedIp,
    serverPort: port,
    searchingSince: nowSec,
    peerSock: peerSock,
    nettyClient: newReactor(),
  )
  result.actions = makeActions(result)
  result.inputSystem = initInputSystem[ActionNames](result.actions)
  result.connectAndQueue(nowSec)
  echo fmt"[MM] Queued at matchmaker {host} ({resolvedIp}):{port} (local UDP 0.0.0.0:{result.peerSock.boundPort})"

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
  # Deterministic order across all peers
  for i in 0 ..< ids.len:
    for j in i + 1 ..< ids.len:
      if ids[j] < ids[i]:
        swap(ids[i], ids[j])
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

proc broadcastToPeers(game: GameState, msg: PeerMsg) =
  for status in game.peers.values:
    game.peerSock.sendPeerMsg(status.endpoint.host, status.endpoint.p2pPort, msg)

proc recordSendError(status: var PeerStatus, peerId: int, err: string) =
  if err.len > 0 and err != status.lastSendError:
    status.lastSendError = err
    let ep = status.endpoint
    echo fmt"[NAT] Send error to peer {peerId} ({ep.host}:{ep.p2pPort}): {err}"

proc observePeerAddress(
    status: var PeerStatus,
    peerId: int,
    pktHost: string,
    pktPort: int,
    nowSec: float,
) =
  status.lastHeard = nowSec
  status.heardFromPeer = true
  if pktHost != status.endpoint.host or pktPort != status.endpoint.p2pPort:
    let oldEp = status.endpoint
    echo fmt"[NAT] Peer {peerId} observed at {pktHost}:{pktPort} (updating target from {oldEp.host}:{oldEp.p2pPort})"
    status.endpoint.host = pktHost
    status.endpoint.p2pPort = pktPort

proc normalizePeerEndpoint(game: GameState, ep: PeerEndpoint): PeerEndpoint =
  result = ep
  if not game.serverIp.isLoopbackIp():
    if ep.host.isLoopbackIp() or
        (not game.serverIp.isPrivateOrLoopbackIp() and ep.host.isPrivateOrLoopbackIp()):
      result.host = game.serverIp

proc updateMatchmaking(game: GameState, nowSec: float) =
  if game.serverConn == nil:
    if game.phase == gpSearching and nowSec - game.lastConnectAttempt >= ReconnectInterval:
      echo fmt"[MM] Reconnecting to matchmaker {game.serverHost}:{game.serverPort}..."
      game.connectAndQueue(nowSec)
    return

  game.nettyClient.tick()

  for dead in game.nettyClient.deadConnections:
    if game.serverConn != nil and dead.id == game.serverConn.id:
      echo fmt"[MM] Lost connection to matchmaker (phase={game.phase}); retrying..."
      game.serverConn = nil
      game.probeConfirmed = false
      if game.phase == gpHolePunching:
        game.phase = gpSearching
        game.readySent = false
        game.peers.clear()
      return

  for rawMsg in game.nettyClient.messages:
    let msg =
      try:
        decodeClientServerMsg(rawMsg.data)
      except CatchableError:
        continue

    case msg.kind
    of csKeepAlive:
      discard

    of csProbeAck:
      if not game.probeConfirmed:
        echo fmt"[NAT] External P2P endpoint confirmed by matchmaker: {msg.externalHost}:{msg.externalPort} (local=:{game.peerSock.boundPort})"
      game.probeConfirmed = true

    of csMatchFound:
      game.myId = msg.yourId
      game.leaderId = msg.leaderId
      game.peers.clear()
      for ep in msg.peers:
        if ep.id != game.myId:
          let fixedEp = game.normalizePeerEndpoint(ep)
          game.peers[fixedEp.id] = PeerStatus(
            endpoint: fixedEp,
            rawEndpoint: ep,
            lastHeard: nowSec,
          )
      echo fmt"[MM] Match found: myId={game.myId}, peers={game.peers.len}"
      for id, status in game.peers:
        let raw = status.rawEndpoint
        let target = status.endpoint
        if raw.host != target.host:
          echo fmt"[NAT] Peer {id}: target={target.host}:{target.p2pPort} (rewritten from {raw.host}:{raw.p2pPort})"
        else:
          echo fmt"[NAT] Peer {id}: target={target.host}:{target.p2pPort}"

    of csStartHolePunch:
      game.phase = gpHolePunching
      game.holePunchStartedAt = nowSec
      game.lastHolePunchLog = nowSec
      game.lastPunchSent = 0.0
      game.lastPortScanSent = nowSec
      echo fmt"[NAT] Starting P2P hole punching (player={game.myId}, localPort={game.peerSock.boundPort})"

    of csStartGame:
      game.leaderId = msg.startLeaderId
      game.leaderOrder = msg.leaderOrder
      game.spawnPlayersFromPeers()
      game.simTick = 0
      game.tickAccum = 0.0
      game.sentLocalTick = false
      game.phase = gpPlaying
      let elapsed = nowSec - game.holePunchStartedAt
      echo fmt"[MM] Match started in {elapsed:.2f}s! player={game.myId}, leader={game.leaderId}, order={game.leaderOrder}"
      game.nettyClient.disconnect(game.serverConn)
      game.serverConn = nil
      return

    of csFindGame, csLeaveQueue, csRegisterP2p, csPeerReady:
      discard

  if game.serverConn != nil:
    if game.phase == gpSearching:
      if not game.probeConfirmed and nowSec - game.lastProbeSent >= ProbeRetryInterval:
        game.sendP2pProbe(nowSec)
      elif game.probeConfirmed and nowSec - game.lastP2pKeepAlive >= P2pKeepAliveInterval:
        game.lastP2pKeepAlive = nowSec
        game.peerSock.sendRawUdp(game.serverIp, game.serverPort, encodeNettyPunch())

    if nowSec - game.lastKeepAliveSent >= KeepAliveInterval:
      game.lastKeepAliveSent = nowSec
      game.nettyClient.sendMsg(game.serverConn, ClientServerMsg(kind: csKeepAlive))

proc handlePeerPackets(game: GameState, nowSec: float) =
  for pkt in game.peerSock.pollPeerPackets():
    case pkt.msg.kind
    of pmHolePunch:
      let sid = pkt.msg.punchSenderId
      if sid in game.peers:
        game.peers[sid].observePeerAddress(sid, pkt.host, pkt.port, nowSec)

    of pmHandshake:
      let sid = pkt.msg.handshakeSenderId
      if sid in game.peers:
        game.peers[sid].observePeerAddress(sid, pkt.host, pkt.port, nowSec)
        if not pkt.msg.ack:
          inc game.peers[sid].handshakeRecv
          game.peers[sid].recvHandshake = true
          let err = game.peerSock.sendPeerMsg(
            game.peers[sid].endpoint.host,
            game.peers[sid].endpoint.p2pPort,
            PeerMsg(
              kind: pmHandshake,
              handshakeSenderId: game.myId,
              ack: true,
              timestamp: pkt.msg.timestamp,
            ),
          )
          game.peers[sid].recordSendError(sid, err)
        else:
          inc game.peers[sid].handshakeAckRecv
          game.peers[sid].ackHandshake = true
          game.peers[sid].pingMs = max(0.0, (nowSec - pkt.msg.timestamp) * 1000.0)

    of pmInput:
      let sid = pkt.msg.inputSenderId
      if sid in game.peers:
        game.peers[sid].observePeerAddress(sid, pkt.host, pkt.port, nowSec)
        if pkt.msg.tick >= game.simTick:
          if pkt.msg.tick notin game.tickInputs:
            game.tickInputs[pkt.msg.tick] = default(Table[int, IVec2])
          game.tickInputs[pkt.msg.tick][sid] = pkt.msg.moveDir

        if game.myId == game.leaderId and pkt.msg.tick in game.localChecksums:
          if pkt.msg.stateChecksum != game.localChecksums[pkt.msg.tick]:
            game.broadcastToPeers(PeerMsg(
              kind: pmSyncState,
              syncTick: game.simTick,
              players: game.players.toSyncStates(),
            ))

    of pmSyncState:
      if game.myId != game.leaderId and pkt.msg.syncTick >= game.simTick:
        for synced in pkt.msg.players:
          for p in game.players.mitems:
            if p.id == synced.id:
              p.gridPos = synced.gridPos
        game.simTick = pkt.msg.syncTick
        game.sentLocalTick = false

proc updateHolePunching(game: GameState, nowSec: float) =
  if nowSec - game.lastPunchSent >= HolePunchInterval:
    game.lastPunchSent = nowSec
    for id, status in game.peers.mpairs:
      if not (status.recvHandshake and status.ackHandshake):
        let punchErr = game.peerSock.sendPeerMsg(
          status.endpoint.host,
          status.endpoint.p2pPort,
          PeerMsg(kind: pmHolePunch, punchSenderId: game.myId),
        )
        inc status.punchesSent
        status.recordSendError(id, punchErr)

        let hsErr = game.peerSock.sendPeerMsg(
          status.endpoint.host,
          status.endpoint.p2pPort,
          PeerMsg(
            kind: pmHandshake,
            handshakeSenderId: game.myId,
            ack: false,
            timestamp: nowSec,
          ),
        )
        inc status.handshakesSent
        status.recordSendError(id, hsErr)

  if nowSec - game.holePunchStartedAt >= PortScanDelaySec and
      nowSec - game.lastPortScanSent >= PortScanInterval:
    game.lastPortScanSent = nowSec
    for status in game.peers.values:
      if not status.heardFromPeer:
        for delta in -4..12:
          if delta != 0:
            let candPort = status.endpoint.p2pPort + delta
            if candPort in 1..65535:
              game.peerSock.sendPeerMsg(
                status.endpoint.host,
                candPort,
                PeerMsg(kind: pmHolePunch, punchSenderId: game.myId),
              )

  if nowSec - game.lastHolePunchLog >= HolePunchLogInterval:
    game.lastHolePunchLog = nowSec
    let elapsed = nowSec - game.holePunchStartedAt
    for id, status in game.peers:
      let ep = status.endpoint
      echo fmt"[NAT] +{elapsed:.1f}s peer={id} target={ep.host}:{ep.p2pPort} heard={status.heardFromPeer} sent={status.handshakesSent} recv(hs={status.handshakeRecv},ack={status.handshakeAckRecv})"

  if not game.readySent and game.allPeersHandshaked() and game.serverConn != nil:
    game.readySent = true
    let avgPing = game.averagePingMs()
    echo fmt"[NAT] P2P handshakes complete (avgPing={avgPing:.1f}ms), sending csPeerReady"
    game.nettyClient.sendMsg(game.serverConn, ClientServerMsg(
      kind: csPeerReady,
      avgPingMs: avgPing,
    ))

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

    game.broadcastToPeers(PeerMsg(
      kind: pmInput,
      inputSenderId: game.myId,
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
      game.broadcastToPeers(PeerMsg(
        kind: pmInput,
        inputSenderId: game.myId,
        tick: game.simTick,
        moveDir: game.sentInputs.getOrDefault(game.simTick, ivec2(0, 0)),
        stateChecksum: game.currentChecksum(),
      ))

proc update(game: GameState, dt: float) =
  let nowSec = epochTime()
  game.handlePeerPackets(nowSec)
  case game.phase
  of gpSearching:
    game.updateMatchmaking(nowSec)
  of gpHolePunching:
    game.updateHolePunching(nowSec)
    game.updateMatchmaking(nowSec)
  of gpPlaying:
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
      let px = originX + x * tileSize
      let py = originY + y * tileSize
      let cellColor: ColorTuple =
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
  of gpSearching:
    let elapsed = int(epochTime() - game.searchingSince)
    let status = if game.serverConn == nil: "Reconnecting to" else: "Searching for match at"
    let msg = fmt"{status} {game.serverHost}:{game.serverPort} (local UDP :{game.peerSock.boundPort}, {elapsed}s)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of gpHolePunching:
    let readyCount = game.handshakedPeerCount()
    let noun = if game.peers.len == 1: "peer" else: "peers"
    let msg = fmt"Player {game.myId}: NAT hole punching & P2P handshake ({readyCount}/{game.peers.len} {noun} ready)..."
    drawText(msg, 40, winH div 2 - 12, 22, RayWhite)
  of gpPlaying:
    game.drawPlaying(winW, winH)

proc main() =
  let cfg = GameConfig.load(copyrightBanner = WindowTitle)
  setConfigFlags(flags(Msaa4xHint, WindowResizable))
  initWindow(WindowWidth, WindowHeight, WindowTitle)
  defer:
    closeWindow()
  setTargetFPS(60)

  var game = initGame(cfg.host, cfg.port, cfg.p2pPort)
  defer:
    game.inputSystem.deinit()
    game.peerSock.close()
    if game.serverConn != nil:
      game.nettyClient.disconnect(game.serverConn)

  while not windowShouldClose():
    game.update(getFrameTime().float)
    drawing:
      game.draw()

when isMainModule:
  main()
