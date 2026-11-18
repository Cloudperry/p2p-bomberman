## Minimal matchmaking server using `treeform/netty`.
##
## Pairs 2 queued players, exchanges peer UDP endpoints for NAT hole punching,
## waits for handshake confirmation from both players, assigns leader order,
## and starts the match.

import std/[algorithm, os, parseopt, strformat, strutils, tables]
import pkg/netty
import ./ClientServerProtocol

const
  DefaultBindHost = "127.0.0.1"
  DefaultBindPort = 1999
  LobbySize = 2

type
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

proc parseArgs(): tuple[host: string, port: int] =
  result = (DefaultBindHost, DefaultBindPort)
  for kind, key, val in getopt():
    if kind in {cmdLongOption, cmdShortOption}:
      case key.toLowerAscii()
      of "host":
        result.host = val
      of "port":
        result.port = parseInt(val)
      else:
        discard

proc removeFromQueue(queue: var seq[QueuedPlayer], conn: Connection) =
  var i = 0
  while i < queue.len:
    if queue[i].conn.id == conn.id:
      queue.delete(i)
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
  let cfg = parseArgs()
  var server = newReactor(cfg.host, cfg.port)
  var queue: seq[QueuedPlayer]
  var connToLobby: Table[uint32, Lobby]

  echo fmt"Matchmaker listening on {cfg.host}:{cfg.port}"

  while true:
    server.tick()

    for dead in server.deadConnections:
      queue.removeFromQueue(dead)
      connToLobby.del(dead.id)

    for rawMsg in server.messages:
      let msg =
        try:
          decodeClientServerMsg(rawMsg.data)
        except CatchableError:
          continue

      case msg.kind
      of csFindGame:
        queue.removeFromQueue(rawMsg.conn)
        queue.add(QueuedPlayer(conn: rawMsg.conn, p2pPort: msg.p2pPort))
        echo fmt"Player queued from {rawMsg.conn.address} (p2pPort={msg.p2pPort})"
        tryFormLobby(server, queue, connToLobby)

      of csLeaveQueue:
        queue.removeFromQueue(rawMsg.conn)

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
