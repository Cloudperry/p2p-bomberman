## Minimal matchmaking server using TCP (`std/net`) for control messaging and
## a raw UDP socket for NAT endpoint discovery.

import std/[algorithm, os, strformat, strutils, tables, times]
import pkg/confutils
import ./MatchmakerProtocol

const
  AppDesc = "P2P Bomberman Matchmaker Server"
  DefaultBindHost = "0.0.0.0"
  DefaultBindPort = 1999
  DefaultProbePort = 0
  DefaultLobbySize = 2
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
    lobbySize* {.
      abbr: "l",
      name: "lobbySize",
      defaultValue: DefaultLobbySize,
      desc: "Number of players required to form a match (minimum 2)"
    .}: int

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

proc removeFromQueue(queue: var seq[QueuedPlayer], connId: uint32): bool =
  var i = 0
  while i < queue.len:
    if queue[i].conn.id == connId:
      queue.delete(i)
      result = true
    else:
      inc i

func allReady(lobby: Lobby): bool =
  for p in lobby.players:
    if not p.ready:
      return false
  true

func batchProbesReady(batch: openArray[QueuedPlayer], nowSec: float): bool =
  for qp in batch:
    if not qp.probeReceived and (nowSec - qp.queuedAt < ProbeWaitTimeout):
      return false
  true

proc computeLeaderOrder(players: seq[LobbyPlayer]): seq[int] =
  var sorted = players
  sorted.sort do (a, b: LobbyPlayer) -> int:
    result = cmp(a.avgPingMs, b.avgPingMs)
    if result == 0:
      result = cmp(a.id, b.id)
  for p in sorted:
    result.add(p.id)

proc prunePendingProbes(pending: var Table[uint64, PendingProbe], nowSec: float) =
  var expired: seq[uint64]
  for token, probe in pending:
    if nowSec - probe.seenAt >= PendingProbeTtl:
      expired.add(token)
  for token in expired:
    pending.del(token)

proc tryFormLobby(
    queue: var seq[QueuedPlayer],
    connToLobby: var Table[uint32, Lobby],
    lobbySize: int,
    nowSec: float,
) =
  while queue.len >= lobbySize:
    if not batchProbesReady(queue[0 ..< lobbySize], nowSec):
      break

    let batch = queue[0 ..< lobbySize]
    queue = queue[lobbySize .. ^1]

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
      summaries.add(
        fmt"p{i}=pub({ep.publicAddr.host}:{ep.publicAddr.port})/lan({ep.localAddr.host}:{ep.localAddr.port})"
      )

    for lp in lobby.players:
      lp.conn.sendMsg(MatchFound(
        yourId: lp.id,
        leaderId: 0,
        peers: endpoints,
      ))
      lp.conn.sendMsg(StartHolePunch())

    let joined = summaries.join(", ")
    echo fmt"[MM] Formed lobby ({lobbySize} players): {joined}"

proc handleNatProbes(
    probeSock: Socket,
    queue: var seq[QueuedPlayer],
    pendingProbes: var Table[uint64, PendingProbe],
    nowSec: float,
) =
  for pkt in probeSock.pollNatProbes():
    case pkt.msg
    of ProbeRegister(token):
      if token != 0'u64:
        var matched = false
        for qp in queue.mitems:
          if qp.probeToken == token:
            matched = true
            let changed = not qp.probeReceived or qp.publicAddr != pkt.sender
            qp.publicAddr = pkt.sender
            qp.probeReceived = true
            qp.conn.sendMsg(ProbeAck(externalAddr: pkt.sender))
            if changed:
              echo fmt"[MM] Probed UDP endpoint for connId={qp.conn.id}: {pkt.sender.host}:{pkt.sender.port}"
            break

        if not matched:
          pendingProbes[token] = PendingProbe(endpoint: pkt.sender, seenAt: nowSec)
    of ProbeKeepAlive:
      discard

proc handleClientMsg(
    conn: TcpMatchConn,
    msg: MatchmakerMsg,
    queue: var seq[QueuedPlayer],
    connToLobby: var Table[uint32, Lobby],
    pendingProbes: var Table[uint64, PendingProbe],
    lobbySize: int,
    nowSec: float,
) =
  case msg
  of FindGame(localHost, localPort, probeToken):
    discard queue.removeFromQueue(conn.id)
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
    queue.add(qp)
    echo fmt"[MM] Queued connId={conn.id} tcp={conn.remoteHost}:{conn.remotePort} lan={qp.localAddr.host}:{qp.localAddr.port} (queue={queue.len}/{lobbySize})"

  of LeaveQueue:
    if queue.removeFromQueue(conn.id):
      echo fmt"[MM] Player left queue: connId={conn.id} (queue={queue.len}/{lobbySize})"

  of KeepAlive:
    conn.sendMsg(KeepAlive())

  of PeerReady(avgPingMs):
    if conn.id in connToLobby:
      let lobby = connToLobby[conn.id]
      var
        senderId = -1
        readyCount = 0
      for lp in lobby.players.mitems:
        if lp.conn.id == conn.id:
          lp.ready = true
          lp.avgPingMs = avgPingMs
          senderId = lp.id
        if lp.ready:
          inc readyCount
      echo fmt"[MM] Player {senderId} ready (avgPing={avgPingMs:.1f}ms, {readyCount}/{lobby.players.len})"
      if lobby.allReady():
        let order = computeLeaderOrder(lobby.players)
        let leaderId = order[0]
        for lp in lobby.players:
          lp.conn.sendMsg(StartGame(
            startLeaderId: leaderId,
            leaderOrder: order,
          ))
          connToLobby.del(lp.conn.id)
        echo fmt"[MM] Started match (leaderId={leaderId}, order={order})"

  of ProbeAck, MatchFound, StartHolePunch, StartGame:
    discard

proc main() =
  let cfg = MatchmakerConfig.load(copyrightBanner = AppDesc)
  if cfg.lobbySize < 2:
    echo fmt"[MM] Invalid --lobbySize={cfg.lobbySize}; must be at least 2"
    quit(1)

  let
    lobbySize = cfg.lobbySize
    udpPort = if cfg.probePort > 0: cfg.probePort else: cfg.port
    tcpServer = newTcpListenSocket(cfg.host, cfg.port)
    probeSock = newUdpProbeSocket(cfg.host, udpPort)
  defer:
    tcpServer.close()
    probeSock.close()

  var
    nextConnId = 1'u32
    clients: seq[TcpMatchConn]
    queue: seq[QueuedPlayer]
    connToLobby: Table[uint32, Lobby]
    pendingProbes: Table[uint64, PendingProbe]

  echo fmt"[MM] Matchmaker listening on TCP {cfg.host}:{cfg.port}, UDP probe {cfg.host}:{udpPort} (lobby size: {lobbySize})"

  while true:
    let nowSec = epochTime()

    while true:
      let client = tcpServer.acceptClient(nextConnId)
      if client == nil:
        break
      clients.add(client)

    handleNatProbes(probeSock, queue, pendingProbes, nowSec)

    var i = 0
    while i < clients.len:
      let c = clients[i]
      for msg in c.pollMsgs():
        handleClientMsg(c, msg, queue, connToLobby, pendingProbes, lobbySize, nowSec)
      if c.closed:
        let wasQueued = queue.removeFromQueue(c.id)
        let wasInLobby = c.id in connToLobby
        connToLobby.del(c.id)
        clients.delete(i)
        echo fmt"[MM] Disconnected connId={c.id} ({c.remoteHost}:{c.remotePort}, wasQueued={wasQueued}, wasInLobby={wasInLobby})"
      else:
        inc i

    if queue.len >= lobbySize:
      tryFormLobby(queue, connToLobby, lobbySize, nowSec)
    if pendingProbes.len > 0:
      prunePendingProbes(pendingProbes, nowSec)

    sleep(10)

when isMainModule:
  main()
