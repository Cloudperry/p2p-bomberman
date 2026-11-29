## Minimal matchmaking server using TCP (`std/net`) for control messaging and
## a raw UDP socket for NAT endpoint discovery.

import std/[algorithm, os, sequtils, strformat, strutils, tables]
import pkg/[chronicles, confutils]
import ./MatchmakerProtocol

logScope:
  topics = "mm"

const
  AppDesc = "P2P Bomberman Matchmaker Server"
  DefaultBindHost = "0.0.0.0"
  DefaultBindPort = 1999
  DefaultProbePort = 0
  ProbeWaitTimeout = 1.5
  PendingProbeTtl = 30.0

type
  MatchmakerConfig = object
    host* {.
      abbr: "H",
      name: "host",
      defaultValue: DefaultBindHost,
      desc: "Interface address to bind the matchmaker server on"
    .}: string
    port* {.
      abbr: "p",
      name: "port",
      defaultValue: DefaultBindPort,
      desc: "TCP port to listen on for matchmaking"
    .}: int
    probePort* {.
      abbr: "u",
      name: "probePort",
      defaultValue: DefaultProbePort,
      desc: "UDP port for NAT port detection (0 = same as --port)"
    .}: int

  MatchmakingQueue = seq[QueuedPlayer]
  MatchmakingQueues = array[MinLobbySize..MaxLobbySize, MatchmakingQueue]

  QueuedPlayer = object
    conn: TcpMatchConn
    publicAddr: EndpointAddr
    localAddr: EndpointAddr
    probeToken: uint64
    probeReceived: bool
    queuedAt: float

  PendingProbe = object
    endpoint: EndpointAddr
    seenAt: float

  LobbyPlayer = object
    id: int
    conn: TcpMatchConn
    ready: bool
    avgPingMs: float

  Lobby = ref object
    players: seq[LobbyPlayer]

proc removeFromQueues(queues: var MatchmakingQueues, connId: uint32): int =
  ## Removes `connId` from any matchmaking queue bucket and returns its lobby size (or `0`).
  for lobbySize, queue in queues.mpairs:
    var i = 0
    while i < queue.len:
      if queue[i].conn.id == connId:
        queue.delete(i)
        result = lobbySize
      else:
        inc i

func allReady(lobby: Lobby): bool =
  lobby.players.allIt(it.ready)

func batchProbesReady(batch: openArray[QueuedPlayer], nowSec: float): bool =
  batch.allIt(it.probeReceived or nowSec - it.queuedAt >= ProbeWaitTimeout)

proc computeLeaderOrder(players: seq[LobbyPlayer]): seq[int] =
  players.sorted(proc(a, b: LobbyPlayer): int =
    result = cmp(a.avgPingMs, b.avgPingMs)
    if result == 0:
      result = cmp(a.id, b.id)
  ).mapIt(it.id)

proc prunePendingProbes(pending: var Table[uint64, PendingProbe], nowSec: float) =
  var expired: seq[uint64]
  for token, probe in pending.pairs:
    if nowSec - probe.seenAt >= PendingProbeTtl:
      expired.add(token)
  for token in expired:
    pending.del(token)

proc tryFormLobby(
    queue: var MatchmakingQueue,
    connToLobby: var Table[uint32, Lobby],
    lobbySize: int,
    nowSec: float,
) =
  while queue.len >= lobbySize:
    if not batchProbesReady(queue[0 ..< lobbySize], nowSec):
      break

    let batch = queue[0 ..< lobbySize]
    queue.delete(0 ..< lobbySize)

    let lobby = Lobby()
    var
      endpoints: seq[PeerEndpoint]
      summaries: seq[string]
    for i, qp in batch:
      let lp = LobbyPlayer(id: i, conn: qp.conn)
      lobby.players.add(lp)
      connToLobby[qp.conn.id] = lobby
      let ep = PeerEndpoint(
        id: i,
        publicAddr: qp.publicAddr,
        localAddr: qp.localAddr,
      )
      endpoints.add(ep)
      summaries.add(fmt"p{i}=pub({ep.publicAddr})/lan({ep.localAddr})")

    for lp in lobby.players:
      lp.conn.sendMsg(MatchFound(
        yourId: lp.id,
        peers: endpoints,
      ))
      lp.conn.sendMsg(StartHolePunch())

    info "Formed lobby", lobbySize, peers = summaries.join(", ")

proc handleNatProbes(
    probeSock: Socket,
    queues: var MatchmakingQueues,
    pendingProbes: var Table[uint64, PendingProbe],
    nowSec: float,
) =
  for pkt in probeSock.pollNatProbes():
    case pkt.msg
    of ProbeRegister(token):
      if token != 0'u64:
        var matched = false
        for queue in queues.mitems:
          for qp in queue.mitems:
            if qp.probeToken == token:
              matched = true
              let changed = not qp.probeReceived or qp.publicAddr != pkt.sender
              qp.publicAddr = pkt.sender
              qp.probeReceived = true
              qp.conn.sendMsg(ProbeAck(externalAddr: pkt.sender))
              if changed:
                info "Probed UDP endpoint", connId = qp.conn.id, externalAddr = pkt.sender
              break
          if matched:
            break

        if not matched:
          pendingProbes[token] = PendingProbe(endpoint: pkt.sender, seenAt: nowSec)
    of ProbeKeepAlive:
      discard

proc handleClientMsg(
    conn: TcpMatchConn,
    msg: MatchmakerMsg,
    queues: var MatchmakingQueues,
    connToLobby: var Table[uint32, Lobby],
    pendingProbes: var Table[uint64, PendingProbe],
    nowSec: float,
) =
  case msg
  of FindGame(localHost, localPort, probeToken, lobbySize):
    let size = lobbySize.int
    if size notin MinLobbySize .. MaxLobbySize:
      warn "Rejected FindGame with invalid lobbySize", connId = conn.id,
        remote = fmt"{conn.remoteHost}:{conn.remotePort}", lobbySize = size
      return
    discard queues.removeFromQueues(conn.id)
    let localAddr = EndpointAddr(
      host: if localHost.len > 0: localHost else: conn.remoteHost,
      port: localPort,
    )
    var qp = QueuedPlayer(
      conn: conn,
      publicAddr: EndpointAddr(host: conn.remoteHost, port: localPort),
      localAddr: localAddr,
      probeToken: probeToken,
      queuedAt: nowSec,
    )
    if probeToken != 0'u64 and probeToken in pendingProbes:
      qp.publicAddr = pendingProbes[probeToken].endpoint
      qp.probeReceived = true
      pendingProbes.del(probeToken)
      conn.sendMsg(ProbeAck(externalAddr: qp.publicAddr))
    queues[size].add(qp)
    info "Player queued", connId = conn.id, tcp = fmt"{conn.remoteHost}:{conn.remotePort}",
      lan = qp.localAddr, queue = fmt"{queues[size].len}/{size}"

  of LeaveQueue:
    let removedSize = queues.removeFromQueues(conn.id)
    if removedSize > 0:
      info "Player left queue", connId = conn.id,
        queue = fmt"{queues[removedSize].len}/{removedSize}"

  of KeepAlive:
    conn.sendMsg(KeepAlive())

  of PeerReady(avgPingMs):
    if conn.id in connToLobby:
      let lobby = connToLobby[conn.id]
      var senderId = -1
      for lp in lobby.players.mitems:
        if lp.conn.id == conn.id:
          lp.ready = true
          lp.avgPingMs = avgPingMs
          senderId = lp.id
      let readyCount = lobby.players.countIt(it.ready)
      info "Player ready", playerId = senderId, avgPingMs = fmt"{avgPingMs:.1f}ms",
        ready = fmt"{readyCount}/{lobby.players.len}"
      if lobby.allReady():
        let order = computeLeaderOrder(lobby.players)
        let leaderId = order[0]
        for lp in lobby.players:
          lp.conn.sendMsg(StartGame(
            startLeaderId: leaderId,
            leaderOrder: order,
          ))
          connToLobby.del(lp.conn.id)
        info "Started match", leaderId, order

  of ProbeAck, MatchFound, StartHolePunch, StartGame:
    discard

proc main() =
  let cfg = MatchmakerConfig.load(copyrightBanner = AppDesc)

  let
    udpPort = if cfg.probePort > 0: cfg.probePort else: cfg.port
    tcpServer = newTcpListenSocket(cfg.host, cfg.port)
    probeSock = newNonBlockingUdpSocket(cfg.host, udpPort)
  defer:
    tcpServer.close()
    probeSock.close()

  var
    nextConnId = 1'u32
    clients: seq[TcpMatchConn]
    queues: MatchmakingQueues
    connToLobby: Table[uint32, Lobby]
    pendingProbes: Table[uint64, PendingProbe]

  info "Matchmaker listening", tcp = fmt"{cfg.host}:{cfg.port}",
    udpProbe = fmt"{cfg.host}:{udpPort}"

  while true:
    let nowSec = monotonicNowSec()

    while true:
      let client = tcpServer.acceptClient(nextConnId)
      if client == nil:
        break
      clients.add(client)

    handleNatProbes(probeSock, queues, pendingProbes, nowSec)

    var i = 0
    while i < clients.len:
      let c = clients[i]
      for msg in c.pollMsgs():
        handleClientMsg(c, msg, queues, connToLobby, pendingProbes, nowSec)
      if c.closed:
        let wasQueued = queues.removeFromQueues(c.id) > 0
        let wasInLobby = c.id in connToLobby
        connToLobby.del(c.id)
        clients.del(i)
        info "Client disconnected", connId = c.id, remote = fmt"{c.remoteHost}:{c.remotePort}",
          wasQueued, wasInLobby
      else:
        inc i

    for lobbySize, queue in queues.mpairs:
      if queue.len >= lobbySize:
        tryFormLobby(queue, connToLobby, lobbySize, nowSec)

    if pendingProbes.len > 0:
      prunePendingProbes(pendingProbes, nowSec)

    sleep(10)

when isMainModule:
  main()
