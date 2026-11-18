## Minimal matchmaking server using `treeform/netty`.
##
## Pairs `lobbySize` queued players (default 2), observes each player's
## NAT-mapped P2P UDP endpoint via `csRegisterP2p`, exchanges endpoints for NAT
## hole punching, waits for handshake confirmation from all players, assigns
## leader order, and starts the match.

import std/[algorithm, os, sets, strformat, strutils, tables, times]
import pkg/[confutils, netty]
import ./ClientServerProtocol

const
  AppDesc = "P2P Bomberman Matchmaker Server"
  DefaultBindHost = "0.0.0.0"
  DefaultBindPort = 1999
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
      desc: "Port to listen on for matchmaking"
    .}: int
    lobbySize* {.
      abbr: "l",
      name: "lobbySize",
      defaultValue: DefaultLobbySize,
      desc: "Number of players required to form a match (minimum 2)"
    .}: int

  QueuedPlayer = object
    conn: Connection
    p2pHost: string
    p2pPort: int
    localP2pPort: int
    probeToken: uint64
    probeReceived: bool
    queuedAt: float

  PendingProbe = object
    host: string
    port: int
    seenAt: float

  LobbyPlayer = object
    id: int
    conn: Connection
    p2pPort: int
    ready: bool
    avgPingMs: float

  Lobby = ref object
    players: seq[LobbyPlayer]

proc removeFromQueue(queue: var seq[QueuedPlayer], conn: Connection): bool =
  var i = 0
  while i < queue.len:
    if queue[i].conn.id == conn.id:
      queue.delete(i)
      result = true
    else:
      inc i

proc allReady(lobby: Lobby): bool =
  for p in lobby.players:
    if not p.ready:
      return false
  true

proc batchProbesReady(batch: openArray[QueuedPlayer], nowSec: float): bool =
  for qp in batch:
    if not qp.probeReceived and (nowSec - qp.queuedAt < ProbeWaitTimeout):
      return false
  true

proc computeLeaderOrder(players: seq[LobbyPlayer]): seq[int] =
  var sortedPlayers = players
  sortedPlayers.sort do (a, b: LobbyPlayer) -> int:
    result = cmp(a.avgPingMs, b.avgPingMs)
    if result == 0:
      result = cmp(a.id, b.id)
  for p in sortedPlayers:
    result.add(p.id)

proc prunePendingProbes(pendingProbes: var Table[uint64, PendingProbe], nowSec: float) =
  var expired: seq[uint64]
  for token, probe in pendingProbes:
    if nowSec - probe.seenAt >= PendingProbeTtl:
      expired.add(token)
  for token in expired:
    pendingProbes.del(token)

proc tryFormLobby(
    server: Reactor,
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
    var endpoints: seq[PeerEndpoint]
    var epSummaries: seq[string]
    for i, qp in batch:
      let lp = LobbyPlayer(id: i, conn: qp.conn, p2pPort: qp.p2pPort)
      lobby.players.add(lp)
      connToLobby[qp.conn.id] = lobby
      let ep = PeerEndpoint(
        id: lp.id,
        host: qp.p2pHost,
        p2pPort: qp.p2pPort,
      )
      endpoints.add(ep)
      epSummaries.add(
        fmt"p{ep.id}={ep.host}:{ep.p2pPort} (local={qp.localP2pPort}, probed={qp.probeReceived}, netty={qp.conn.address})"
      )

    for lp in lobby.players:
      server.sendMsg(lp.conn, ClientServerMsg(
        kind: csMatchFound,
        yourId: lp.id,
        leaderId: 0,
        peers: endpoints,
      ))
      server.sendMsg(lp.conn, ClientServerMsg(kind: csStartHolePunch))

    let joined = epSummaries.join(", ")
    echo fmt"[MM] Formed lobby ({lobbySize} players): {joined}; sent csMatchFound + csStartHolePunch"

proc main() =
  let cfg = MatchmakerConfig.load(copyrightBanner = AppDesc)
  if cfg.lobbySize < 2:
    echo fmt"[MM] Invalid --lobbySize={cfg.lobbySize}; must be at least 2"
    quit(1)

  let lobbySize = cfg.lobbySize
  var server = newReactor(cfg.host, cfg.port)
  var queue: seq[QueuedPlayer]
  var connToLobby: Table[uint32, Lobby]
  var pendingProbes: Table[uint64, PendingProbe]
  var probeConnIds: HashSet[uint32]

  echo fmt"[MM] Matchmaker listening on {cfg.host}:{cfg.port} (lobby size: {lobbySize})"

  while true:
    server.tick()
    let nowSec = epochTime()

    for dead in server.deadConnections:
      if dead.id in probeConnIds:
        probeConnIds.excl(dead.id)
      else:
        let wasQueued = queue.removeFromQueue(dead)
        let wasInLobby = dead.id in connToLobby
        connToLobby.del(dead.id)
        echo fmt"[MM] Player disconnected: {dead.address} (connId={dead.id}, wasQueued={wasQueued}, wasInLobby={wasInLobby})"

    for rawMsg in server.messages:
      let msg =
        try:
          decodeClientServerMsg(rawMsg.data)
        except CatchableError as e:
          echo fmt"[MM] Failed to decode msg from {rawMsg.conn.address}: {e.msg}"
          continue

      case msg.kind
      of csFindGame:
        discard queue.removeFromQueue(rawMsg.conn)
        var qp = QueuedPlayer(
          conn: rawMsg.conn,
          p2pHost: rawMsg.conn.address.host,
          p2pPort: msg.p2pPort,
          localP2pPort: msg.p2pPort,
          probeToken: msg.probeToken,
          probeReceived: false,
          queuedAt: nowSec,
        )
        if msg.probeToken != 0'u64 and msg.probeToken in pendingProbes:
          let probe = pendingProbes[msg.probeToken]
          pendingProbes.del(msg.probeToken)
          qp.p2pHost = probe.host
          qp.p2pPort = probe.port
          qp.probeReceived = true
          server.sendMsg(qp.conn, ClientServerMsg(
            kind: csProbeAck,
            externalHost: qp.p2pHost,
            externalPort: qp.p2pPort,
          ))
        queue.add(qp)
        echo fmt"[MM] Player queued connId={rawMsg.conn.id} netty={rawMsg.conn.address} p2p={qp.p2pHost}:{qp.p2pPort} (local={qp.localP2pPort}, probed={qp.probeReceived}, queue={queue.len}/{lobbySize})"

      of csRegisterP2p:
        let extHost = rawMsg.conn.address.host
        let extPort = rawMsg.conn.address.port.int
        probeConnIds.incl(rawMsg.conn.id)
        server.disconnect(rawMsg.conn)

        var matched = false
        for qp in queue.mitems:
          if msg.regToken != 0'u64 and qp.probeToken == msg.regToken:
            matched = true
            let changed = not qp.probeReceived or qp.p2pHost != extHost or qp.p2pPort != extPort
            qp.p2pHost = extHost
            qp.p2pPort = extPort
            qp.probeReceived = true
            server.sendMsg(qp.conn, ClientServerMsg(
              kind: csProbeAck,
              externalHost: extHost,
              externalPort: extPort,
            ))
            if changed:
              echo fmt"[MM] Registered P2P endpoint for connId={qp.conn.id}: {extHost}:{extPort} (local={qp.localP2pPort})"
            break

        if not matched and msg.regToken != 0'u64:
          pendingProbes[msg.regToken] = PendingProbe(
            host: extHost,
            port: extPort,
            seenAt: nowSec,
          )

      of csLeaveQueue:
        if queue.removeFromQueue(rawMsg.conn):
          echo fmt"[MM] Player left queue: {rawMsg.conn.address} (queue={queue.len}/{lobbySize})"

      of csKeepAlive:
        server.sendMsg(rawMsg.conn, ClientServerMsg(kind: csKeepAlive))

      of csPeerReady:
        if rawMsg.conn.id in connToLobby:
          let lobby = connToLobby[rawMsg.conn.id]
          var senderId = -1
          var readyCount = 0
          for lp in lobby.players.mitems:
            if lp.conn.id == rawMsg.conn.id:
              lp.ready = true
              lp.avgPingMs = msg.avgPingMs
              senderId = lp.id
            if lp.ready:
              inc readyCount
          echo fmt"[MM] Player {senderId} ({rawMsg.conn.address}) ready (avgPing={msg.avgPingMs:.1f}ms, {readyCount}/{lobby.players.len})"
          if lobby.allReady():
            let order = computeLeaderOrder(lobby.players)
            let leaderId = order[0]
            for lp in lobby.players:
              server.sendMsg(lp.conn, ClientServerMsg(
                kind: csStartGame,
                startLeaderId: leaderId,
                leaderOrder: order,
              ))
              connToLobby.del(lp.conn.id)
            echo fmt"[MM] Started match (leaderId={leaderId}, order={order})"
        else:
          echo fmt"[MM] Ignoring csPeerReady from unknown/expired connId={rawMsg.conn.id} ({rawMsg.conn.address})"

      of csProbeAck, csMatchFound, csStartHolePunch, csStartGame:
        discard

    if queue.len >= lobbySize:
      tryFormLobby(server, queue, connToLobby, lobbySize, nowSec)
    if pendingProbes.len > 0:
      prunePendingProbes(pendingProbes, nowSec)

    sleep(10)

when isMainModule:
  main()
