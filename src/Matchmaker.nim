## Minimal matchmaking server using TCP (`std/net`) for control messaging and
## a raw UDP socket on the same port for NAT endpoint discovery.

import std/[algorithm, net, options, os, sequtils, strformat, strutils, tables]
import pkg/[chronicles, confutils]
import ./[AppConfig, MatchmakerProtocol]

logScope:
  topics = "mm"

const
  AppDesc = "P2P Bomberman Matchmaker Server"
  MatchmakerConfigFile = "matchmaker.toml"
  DefaultBindHost* = "0.0.0.0"
  DefaultBindPort* = 1999
  ProbeWaitTimeout* = 1.5
  PendingProbeTtl* = 30.0

type
  MatchmakerConfig = object
    configFile* {.
      abbr: "c",
      name: "configFile",
      desc: "Path to TOML configuration file"
    .}: Option[InputFile]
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
      desc: "TCP and UDP port to listen on for matchmaking and NAT probing"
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

  MatchmakerServer* = object ## Steppable TCP matchmaking + UDP NAT-probe server instance.
    tcpServer*: Socket
    probeSock*: Socket
    port*: int
    nextConnId: uint32
    clients: seq[TcpMatchConn]
    queues: MatchmakingQueues
    connToLobby: Table[uint32, Lobby]
    pendingProbes: Table[uint64, PendingProbe]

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

proc initMatchmakerServer*(
    host = DefaultBindHost,
    port = DefaultBindPort,
): MatchmakerServer =
  ## Binds the TCP listen socket and UDP NAT-probe socket on the same port
  ## (`0` selects an ephemeral port shared by both sockets).
  let tcpServer = newTcpListenSocket(host, port)
  let (_, boundPort) = tcpServer.getLocalAddr()
  var probeSock: Socket
  try:
    probeSock = newNonBlockingUdpSocket(host, boundPort.int)
  except CatchableError:
    tcpServer.close()
    raise
  result = MatchmakerServer(
    tcpServer: tcpServer,
    probeSock: probeSock,
    port: boundPort.int,
    nextConnId: 1'u32,
  )

proc close*(server: var MatchmakerServer) =
  ## Closes all active client connections and the server's listen/probe sockets.
  for c in server.clients:
    c.close()
  server.clients.setLen(0)
  if server.tcpServer != nil:
    server.tcpServer.close()
    server.tcpServer = nil
  if server.probeSock != nil:
    server.probeSock.close()
    server.probeSock = nil

proc stepMatchmaker*(server: var MatchmakerServer, nowSec = monotonicNowSec()) =
  ## Runs one non-blocking server tick: accepts clients, processes probes/messages, and forms lobbies.
  while true:
    let client = server.tcpServer.acceptClient(server.nextConnId)
    if client == nil:
      break
    server.clients.add(client)

  handleNatProbes(server.probeSock, server.queues, server.pendingProbes, nowSec)

  var i = 0
  while i < server.clients.len:
    let c = server.clients[i]
    let messages = c.pollMsgs()
    if c.closed:
      let wasQueued = server.queues.removeFromQueues(c.id) > 0
      let wasInLobby = c.id in server.connToLobby
      if wasInLobby:
        let lobby = server.connToLobby[c.id]
        for player in lobby.players:
          server.connToLobby.del(player.conn.id)
          # An EOF puts the remaining clients back into matchmaking.
          player.conn.close()
      server.clients.del(i)
      info "Client disconnected", connId = c.id, remote = fmt"{c.remoteHost}:{c.remotePort}",
        wasQueued, wasInLobby
    else:
      for msg in messages:
        handleClientMsg(c, msg, server.queues, server.connToLobby, server.pendingProbes, nowSec)
      inc i

  for lobbySize, queue in server.queues.mpairs:
    if queue.len >= lobbySize:
      tryFormLobby(queue, server.connToLobby, lobbySize, nowSec)

  if server.pendingProbes.len > 0:
    prunePendingProbes(server.pendingProbes, nowSec)

proc main() =
  let cfg = MatchmakerConfig.load(
    copyrightBanner = AppDesc,
    secondarySources = proc(
      conf: MatchmakerConfig,
      sources: auto,
    ) {.gcsafe, raises: [ConfigurationError].} =
      sources.loadTomlConfigSource(MatchmakerConfigFile, conf.configFile),
  )
  var server = initMatchmakerServer(cfg.host, cfg.port)
  defer:
    server.close()

  info "Matchmaker listening", endpoint = fmt"{cfg.host}:{server.port}"

  while true:
    server.stepMatchmaker()
    sleep(10)

when isMainModule:
  main()
