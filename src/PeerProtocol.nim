## Peer-to-peer raw UDP protocol for NAT hole punching, handshakes, and
## grid-based gameplay synchronization.

import std/[hashes, nativesockets, net, oserrors, strformat]
import pkg/[flatty, vmath]

const
  MaxUdpPacketBytes* = 1400

type
  PeerMsgKind* = enum ## Minimal peer-to-peer messages sent over raw UDP.
    pmHolePunch
    pmHandshake
    pmInput
    pmSyncState

  PlayerSyncState* = object ## Authoritative player grid state sent on checksum mismatch.
    id*: int
    gridPos*: IVec2

  PeerMsg* = object
    case kind*: PeerMsgKind
    of pmHolePunch:
      punchSenderId*: int
    of pmHandshake:
      handshakeSenderId*: int
      ack*: bool
      timestamp*: float
    of pmInput:
      inputSenderId*: int
      tick*: uint64
      moveDir*: IVec2
      stateChecksum*: uint64
    of pmSyncState:
      syncTick*: uint64
      players*: seq[PlayerSyncState]

  ReceivedPeerPacket* = object ## Decoded UDP packet paired with its sender address.
    host*: string
    port*: int
    msg*: PeerMsg

  PeerSocket* = object ## Non-blocking raw UDP socket bound for P2P traffic.
    socket*: Socket
    boundPort*: int

proc initPeerSocket*(port = 0, host = "0.0.0.0"): PeerSocket =
  ## Opens and binds a non-blocking UDP socket. Uses an ephemeral port if `port == 0`.
  let sock = newSocket(
    Domain.AF_INET, SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP, buffered = false
  )
  sock.getFd().setBlocking(false)
  sock.bindAddr(Port(port), host)
  let (_, localPort) = sock.getLocalAddr()
  result = PeerSocket(socket: sock, boundPort: localPort.int)

proc close*(ps: var PeerSocket) =
  ## Closes the underlying UDP socket if open.
  if ps.socket != nil:
    ps.socket.close()
    ps.socket = nil

proc encode*(msg: PeerMsg): string =
  ## Serializes a `PeerMsg` for UDP transmission.
  toFlatty(msg)

proc decodePeerMsg*(data: string): PeerMsg =
  ## Deserializes a `PeerMsg` from raw UDP bytes.
  fromFlatty(data, PeerMsg)

proc sendPeerMsg*(
    ps: PeerSocket, host: string, port: int, msg: PeerMsg
): string {.discardable.} =
  ## Sends a raw UDP `PeerMsg` to `(host, port)`. Returns an error string on failure.
  try:
    ps.socket.sendTo(host, Port(port), msg.encode())
  except OSError as e:
    result = fmt"OSError({e.errorCode}): {e.msg}"

proc pollPeerPackets*(ps: PeerSocket): seq[ReceivedPeerPacket] =
  ## Drains all currently queued UDP packets from the non-blocking socket.
  var
    buf = newStringOfCap(MaxUdpPacketBytes)
    srcHost = ""
    srcPort = Port(0)

  while true:
    try:
      let n = ps.socket.recvFrom(buf, MaxUdpPacketBytes, srcHost, srcPort)
      if n <= 0:
        break
      try:
        let msg = decodePeerMsg(buf)
        result.add(ReceivedPeerPacket(host: srcHost, port: srcPort.int, msg: msg))
      except CatchableError as e:
        echo fmt"[UDP] Decode failed ({n} bytes from {srcHost}:{srcPort.int}): {e.msg}"
    except OSError as e:
      let err = osLastError()
      if err.int notin {11, 35}: # EAGAIN / EWOULDBLOCK
        echo fmt"[UDP] recvFrom error ({err.int}): {e.msg}"
      break

proc computeStateChecksum*(players: openArray[PlayerSyncState]): uint64 =
  ## Computes a deterministic checksum over player IDs and grid positions.
  var h: Hash = 0
  for p in players:
    h = h !& hash(p.id)
    h = h !& hash(p.gridPos.x)
    h = h !& hash(p.gridPos.y)
  result = cast[uint64](!$h)
