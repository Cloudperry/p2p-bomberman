## Minimal matchmaking server using `treeform/netty`.
##
## Pairs 2 queued players, exchanges peer UDP endpoints for NAT hole punching,
## waits for handshake confirmation from both players, assigns leader order,
## and starts the match.

import std/[algorithm, os, strformat, tables]
import pkg/[confutils, netty]
import ./ClientServerProtocol

const
  AppDesc = "P2P Bomberman Matchmaker Server"
  DefaultBindHost = "0.0.0.0"
  DefaultBindPort = 1999
  LobbySize = 2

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

  QueuedPlayer = object
    conn: Connection
    p2pPort: int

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

proc computeLeaderOrder(players: seq[LobbyPlayer]): seq[int] =
  var sortedPlayers = players
  sortedPlayers.sort do (a, b: LobbyPlayer) -> int:
    result = cmp(a.avgPingMs, b.avgPingMs)
    if result == 0:
      result = cmp(a.id, b.id)
  for p in sortedPlayers:
    result.add(p.id)

proc tryFormLobby(
    server: Reactor,
    queue: var seq[QueuedPlayer],
    connToLobby: var Table[uint32, Lobby],
) =
  while queue.len >= LobbySize:
    let batch = queue[0 ..< LobbySize]
    queue = queue[LobbySize .. ^1]

    let lobby = Lobby()
    var endpoints: seq[PeerEndpoint]
    for i, qp in batch:
      let lp = LobbyPlayer(id: i, conn: qp.conn, p2pPort: qp.p2pPort)
      lobby.players.add(lp)
      connToLobby[qp.conn.id] = lobby
      endpoints.add(PeerEndpoint(
        id: lp.id,
        host: qp.conn.address.host,
        p2pPort: qp.p2pPort,
      ))

    for lp in lobby.players:
      server.sendMsg(lp.conn, ClientServerMsg(
        kind: csMatchFound,
        yourId: lp.id,
        leaderId: 0,
        peers: endpoints,
      ))
      server.sendMsg(lp.conn, ClientServerMsg(kind: csStartHolePunch))

    echo fmt"Formed lobby with {LobbySize} players, sent csMatchFound + csStartHolePunch"

proc main() =
  let cfg = MatchmakerConfig.load(copyrightBanner = AppDesc)
  var server = newReactor(cfg.host, cfg.port)
  var queue: seq[QueuedPlayer]
  var connToLobby: Table[uint32, Lobby]

  echo fmt"Matchmaker listening on {cfg.host}:{cfg.port} (lobby size: {LobbySize})"

  while true:
    server.tick()

    for dead in server.deadConnections:
      let wasQueued = queue.removeFromQueue(dead)
      let wasInLobby = dead.id in connToLobby
      connToLobby.del(dead.id)
      echo fmt"Player disconnected: {dead.address} (id={dead.id}, wasQueued={wasQueued}, wasInLobby={wasInLobby})"

    for rawMsg in server.messages:
      let msg =
        try:
          decodeClientServerMsg(rawMsg.data)
        except CatchableError:
          continue

      case msg.kind
      of csFindGame:
        discard queue.removeFromQueue(rawMsg.conn)
        queue.add(QueuedPlayer(conn: rawMsg.conn, p2pPort: msg.p2pPort))
        echo fmt"Player queued from {rawMsg.conn.address} (p2pPort={msg.p2pPort}, queue={queue.len}/{LobbySize})"
        tryFormLobby(server, queue, connToLobby)

      of csLeaveQueue:
        if queue.removeFromQueue(rawMsg.conn):
          echo fmt"Player left queue: {rawMsg.conn.address} (queue={queue.len}/{LobbySize})"

      of csKeepAlive:
        server.sendMsg(rawMsg.conn, ClientServerMsg(kind: csKeepAlive))

      of csPeerReady:
        if rawMsg.conn.id in connToLobby:
          let lobby = connToLobby[rawMsg.conn.id]
          for lp in lobby.players.mitems:
            if lp.conn.id == rawMsg.conn.id:
              lp.ready = true
              lp.avgPingMs = msg.avgPingMs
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
            echo fmt"Started match (leaderId={leaderId}, order={order})"

      of csMatchFound, csStartHolePunch, csStartGame:
        discard

    sleep(10)

when isMainModule:
  main()
