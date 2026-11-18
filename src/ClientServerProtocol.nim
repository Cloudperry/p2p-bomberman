## Client-server matchmaking protocol carried over `treeform/netty`.

import pkg/[netty, flatty]

type
  PeerEndpoint* = object ## Network endpoint and assigned ID for a lobby peer.
    id*: int
    host*: string
    p2pPort*: int

  ClientServerMsgKind* = enum ## Minimal client-server matchmaking messages.
    csFindGame
    csLeaveQueue
    csKeepAlive
    csMatchFound
    csStartHolePunch
    csPeerReady
    csStartGame

  ClientServerMsg* = object
    case kind*: ClientServerMsgKind
    of csFindGame:
      p2pPort*: int
    of csLeaveQueue, csKeepAlive:
      discard
    of csMatchFound:
      yourId*: int
      leaderId*: int
      peers*: seq[PeerEndpoint]
    of csStartHolePunch:
      discard
    of csPeerReady:
      avgPingMs*: float
    of csStartGame:
      startLeaderId*: int
      leaderOrder*: seq[int]

proc encode*(msg: ClientServerMsg): string =
  ## Serializes a client-server message into bytes.
  toFlatty(msg)

proc decodeClientServerMsg*(data: string): ClientServerMsg =
  ## Deserializes bytes into a `ClientServerMsg` (`cs*`).
  fromFlatty(data, ClientServerMsg)

proc sendMsg*(reactor: Reactor, conn: Connection, msg: ClientServerMsg) =
  ## Sends a serialized `ClientServerMsg` over a Netty connection.
  reactor.send(conn, msg.encode())
