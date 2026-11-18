## Peer-to-peer raw UDP protocol for NAT hole punching, handshakes, and
## grid-based gameplay synchronization.

import std/[hashes, nativesockets, net, oserrors, strformat]
import pkg/[flatty, flatty/binny, vmath]

const
  MaxUdpPacketBytes* = 1400
  NettyPartMagic = 0xFFDDFF33'u32
  NettyAckMagic = 0xFF33FF11'u32
  NettyDisconnectMagic = 0xFF77FF99'u32
  NettyPunchMagic = 0x00000000'u32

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

func isLoopbackIp*(host: string): bool =
  ## Returns true if `host` is a loopback or unspecified address.
  if host in ["localhost", "::1", "0.0.0.0"]:
    return true
  try:
    let ip = parseIpAddress(host)
    case ip.family
    of IpAddressFamily.IPv4:
      result = ip.address_v4[0] in {0'u8, 127'u8}
    of IpAddressFamily.IPv6:
      result = ip == parseIpAddress("::1")
  except ValueError:
    result = false

func isPrivateOrLoopbackIp*(host: string): bool =
  ## Returns true if `host` is loopback, RFC1918 LAN, or link-local.
  if host.isLoopbackIp():
    return true
  try:
    let ip = parseIpAddress(host)
    if ip.family == IpAddressFamily.IPv4:
      let a = ip.address_v4[0]
      let b = ip.address_v4[1]
      result =
        a == 10'u8 or
        (a == 172'u8 and b in 16'u8..31'u8) or
        (a == 192'u8 and b == 168'u8) or
        (a == 169'u8 and b == 254'u8)
  except ValueError:
    result = false

proc encode*(msg: PeerMsg): string =
  ## Serializes a `PeerMsg` for UDP transmission.
  toFlatty(msg)

proc decodePeerMsg*(data: string): PeerMsg =
  ## Deserializes a `PeerMsg` from raw UDP bytes.
  fromFlatty(data, PeerMsg)

proc encodeNettySinglePart*(connId: uint32, payload: string): string =
  ## Wraps `payload` in a single-part `netty` data frame so `PeerSocket` can
  ## register its NAT-mapped UDP endpoint on the matchmaker's `netty` port.
  result = newStringOfCap(16 + payload.len)
  result.addUint32(NettyPartMagic)
  result.addUint32(0'u32)
  result.addUint32(connId)
  result.addUint16(0'u16)
  result.addUint16(1'u16)
  result.addStr(payload)

proc encodeNettyPunch*(): string =
  ## Builds a `netty` punch-magic keepalive packet ignored by the server reactor.
  result = newStringOfCap(8)
  result.addUint32(NettyPunchMagic)
  result.addUint32(0'u32)

proc sendRawUdp*(
    ps: PeerSocket, host: string, port: int, data: string
): string {.discardable.} =
  ## Sends raw bytes over UDP to `(host, port)`. Returns an error string on failure.
  try:
    ps.socket.sendTo(host, Port(port), data)
  except OSError as e:
    result = fmt"OSError({e.errorCode}): {e.msg}"

proc sendPeerMsg*(
    ps: PeerSocket, host: string, port: int, msg: PeerMsg
): string {.discardable.} =
  ## Sends a raw UDP `PeerMsg` to `(host, port)`. Returns an error string on failure.
  ps.sendRawUdp(host, port, msg.encode())

proc isNettyControlReply(buf: string): bool =
  if buf.len < 8:
    return false
  let magic = buf.readUint32(0)
  magic == NettyAckMagic or magic == NettyDisconnectMagic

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
      if buf.isNettyControlReply():
        continue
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
