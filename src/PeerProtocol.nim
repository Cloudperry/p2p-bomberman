## Peer-to-peer raw UDP protocol for NAT hole punching, handshakes, and
## grid-based gameplay synchronization using Nim 2.4 sum types.

import std/[hashes, nativesockets, net]
import pkg/[flatty, vmath]
import ./MatchmakerProtocol

const
  MaxUdpPacketBytes* = 1400

type
  PlayerSyncState* = object ## Authoritative player grid state sent on checksum mismatch.
    id*: int
    gridPos*: IVec2

  PeerMsg* = object ## Peer-to-peer sum-type messages sent over raw UDP.
    senderId*: int
    case
    of HolePunch:
      discard
    of Handshake:
      ack*: bool
      timestamp*: float
    of PeerInput:
      tick*: uint64
      moveDir*: IVec2
      stateChecksum*: uint64
    of SyncState:
      syncTick*: uint64
      players*: seq[PlayerSyncState]

  ReceivedPeerPacket* = object ## Decoded UDP packet paired with its sender address.
    sender*: EndpointAddr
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

proc resolveIpv4*(host: string): string =
  ## Resolves `host` to an IPv4 string if it is a hostname; returns `host` on failure.
  if isIpAddress(host):
    return host
  try:
    let info = getHostByName(host)
    if info.addrtype == AF_INET and info.addrList.len > 0:
      return info.addrList[0]
  except CatchableError:
    discard
  result = host

proc encode*(msg: PeerMsg): string =
  ## Serializes a `PeerMsg` for UDP transmission.
  toFlatty(msg)

proc decodePeerMsg*(data: string): PeerMsg =
  ## Deserializes a `PeerMsg` from raw UDP bytes.
  fromFlatty(data, PeerMsg)

proc sendPeerMsg*(ps: PeerSocket, target: EndpointAddr, msg: PeerMsg) =
  ## Sends a raw UDP `PeerMsg` to `target`.
  if not target.isValid():
    return
  try:
    ps.socket.sendTo(target.host, Port(target.port), msg.encode())
  except OSError:
    discard

proc sendNatProbe*(ps: PeerSocket, host: string, port: int, msg: NatProbeMsg) =
  ## Sends a NAT discovery probe from the P2P UDP socket to the matchmaker's UDP port.
  ps.socket.sendNatProbe(host, port, msg)

proc pollPeerPackets*(ps: PeerSocket): seq[ReceivedPeerPacket] =
  ## Drains all queued `PeerMsg` UDP datagrams from the non-blocking socket.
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
        result.add(ReceivedPeerPacket(
          sender: EndpointAddr(host: srcHost, port: srcPort.int),
          msg: decodePeerMsg(buf),
        ))
      except CatchableError:
        discard
    except OSError:
      break

proc computeStateChecksum*(players: openArray[PlayerSyncState]): uint64 =
  ## Computes a deterministic checksum over player IDs and grid positions.
  var h: Hash = 0
  for p in players:
    h = h !& hash(p.id)
    h = h !& hash(p.gridPos.x)
    h = h !& hash(p.gridPos.y)
  result = cast[uint64](!$h)
