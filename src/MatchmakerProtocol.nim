## Matchmaker protocol: length-prefixed TCP control channel (`std/net`) and
## raw UDP NAT endpoint discovery using Nim 2.4 sum types.

import std/[nativesockets, net, oserrors, strformat]
when defined(windows):
  import std/winlean
else:
  import std/posix
import pkg/[chronicles, flatty, flatty/binny]
import ./NetCommon

export NetCommon

logScope:
  topics = "mm"

const
  MaxTcpFrameBytes* = 65_536
  MaxProbePacketBytes* = 256

type
  MatchmakerMsg* = object ## Client-matchmaker TCP sum-type messages.
    case
    of FindGame:
      localHost*: string
      localPort*: int
      probeToken*: uint64
    of LeaveQueue, KeepAlive, StartHolePunch:
      discard
    of ProbeAck:
      externalAddr*: EndpointAddr
    of MatchFound:
      yourId*: int
      leaderId*: int
      peers*: seq[PeerEndpoint]
    of PeerReady:
      avgPingMs*: float
    of StartGame:
      startLeaderId*: int
      leaderOrder*: seq[int]

  NatProbeMsg* = object ## Outbound UDP NAT-probe datagram sent from client `PeerSocket` to matchmaker.
    case
    of ProbeRegister:
      token*: uint64
    of ProbeKeepAlive:
      discard

  ReceivedNatProbe* = ReceivedUdpPacket[NatProbeMsg]

  TcpMatchConn* = ref object ## Non-blocking length-framed TCP connection.
    id*: uint32
    socket*: Socket
    remoteHost*: string
    remotePort*: int
    rxBuf*: string
    closed*: bool

proc encode*(msg: MatchmakerMsg): string =
  ## Serializes a `MatchmakerMsg` with a 4-byte length prefix for TCP transport.
  let payload = toFlatty(msg)
  result = newStringOfCap(4 + payload.len)
  result.addUint32(payload.len.uint32)
  result.add(payload)

proc decodeMatchmakerMsg*(payload: string): MatchmakerMsg =
  ## Deserializes an unframed `MatchmakerMsg` payload, rejecting trailing bytes.
  decodeFlattyExact(payload, MatchmakerMsg)

proc isWouldBlock(err: OSErrorCode): bool =
  when defined(windows):
    err.int == WSAEWOULDBLOCK
  else:
    err.int == EAGAIN or err.int == EWOULDBLOCK

proc newTcpListenSocket*(host: string, port: int): Socket =
  ## Creates, binds, and listens on a non-blocking TCP server socket.
  result = newSocket(Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, buffered = false)
  result.setSockOpt(OptReuseAddr, true)
  result.getFd().setBlocking(false)
  result.bindAddr(Port(port), host)
  result.listen()

proc connectTcpMatchmaker*(host: string, port: int, connId = 1'u32): TcpMatchConn =
  ## Connects a TCP socket to the matchmaker and switches it to non-blocking mode.
  let sock = newSocket(
    Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, buffered = false
  )
  sock.connect(host, Port(port))
  sock.getFd().setBlocking(false)
  result = TcpMatchConn(
    id: connId,
    socket: sock,
    remoteHost: host,
    remotePort: port,
  )

proc localHostIp*(conn: TcpMatchConn): string =
  ## Returns the local interface IP used for `conn` (useful as the LAN ICE candidate).
  if conn == nil or conn.socket == nil:
    return ""
  try:
    let (ip, _) = conn.socket.getLocalAddr()
    result = ip
  except CatchableError:
    result = ""

proc close*(conn: TcpMatchConn) =
  ## Closes `conn` if still open.
  if conn != nil and not conn.closed:
    conn.closed = true
    if conn.socket != nil:
      try:
        conn.socket.close()
      except CatchableError:
        discard
      conn.socket = nil

proc acceptClient*(listenSock: Socket, nextId: var uint32): TcpMatchConn =
  ## Accepts a pending TCP client if available; returns `nil` when none is queued.
  var
    clientSock: Socket
    remoteHost = ""
  try:
    listenSock.acceptAddr(clientSock, remoteHost, inheritable = false)
    if clientSock == nil:
      return nil
    clientSock.getFd().setBlocking(false)
    let (_, remotePort) = clientSock.getPeerAddr()
    let id = nextId
    inc nextId
    result = TcpMatchConn(
      id: id,
      socket: clientSock,
      remoteHost: remoteHost,
      remotePort: remotePort.int,
    )
  except OSError:
    result = nil

proc sendMsg*(conn: TcpMatchConn, msg: MatchmakerMsg): bool {.discardable.} =
  ## Sends a length-framed `MatchmakerMsg` over TCP. Marks `conn` closed on fatal error.
  if conn == nil or conn.closed or conn.socket == nil:
    return false
  let frame = msg.encode()
  var sentTotal = 0
  while sentTotal < frame.len:
    try:
      let n = conn.socket.send(addr frame[sentTotal], frame.len - sentTotal)
      if n <= 0:
        conn.close()
        return false
      sentTotal += n
    except OSError:
      let err = osLastError()
      if isWouldBlock(err):
        # Note: Partial writes are not buffered in a TX queue. With the current
        # matchmaker messages (< 1 KB total over a connection's lifetime vs
        # 16-128 KB OS send buffers), this is not hit in practice. If `TcpMatchConn`
        # is later reused for large or high-throughput traffic, buffer the unsent
        # tail (or close `conn` on partial write) to avoid corrupting TCP framing.
        break
      conn.close()
      return false
  result = sentTotal == frame.len

proc pollMsgs*(conn: TcpMatchConn): seq[MatchmakerMsg] =
  ## Reads available bytes from `conn` and returns all complete `MatchmakerMsg` frames.
  ## Invalid or malformed frames are logged and rejected.
  if conn == nil or conn.closed or conn.socket == nil:
    return
  var chunk = newString(4096)
  while true:
    try:
      let n = conn.socket.recv(addr chunk[0], chunk.len)
      if n == 0:
        conn.close()
        break
      if n < 0:
        break
      conn.rxBuf.add(chunk[0 ..< n])
    except OSError:
      let err = osLastError()
      if not isWouldBlock(err):
        conn.close()
      break

  var offset = 0
  while conn.rxBuf.len - offset >= 4:
    let frameLen = conn.rxBuf.readUint32(offset).int
    if frameLen <= 0 or frameLen > MaxTcpFrameBytes:
      error "Closing TCP connection due to invalid frame length",
        connId = conn.id, remote = fmt"{conn.remoteHost}:{conn.remotePort}", frameLen
      conn.close()
      return
    if conn.rxBuf.len - offset < 4 + frameLen:
      break
    let payload = conn.rxBuf[offset + 4 ..< offset + 4 + frameLen]
    offset += 4 + frameLen
    try:
      result.add(decodeMatchmakerMsg(payload))
    except CatchableError as e:
      error "Rejected invalid TCP MatchmakerMsg",
        connId = conn.id, remote = fmt"{conn.remoteHost}:{conn.remotePort}",
        bytes = payload.len, err = e.msg
    except Defect as d:
      error "Rejected truncated/malformed TCP MatchmakerMsg",
        connId = conn.id, remote = fmt"{conn.remoteHost}:{conn.remotePort}",
        bytes = payload.len, err = d.msg

  if offset > 0:
    conn.rxBuf = conn.rxBuf[offset .. ^1]

proc newUdpProbeSocket*(host: string, port: int): Socket =
  ## Opens and binds a non-blocking UDP socket for NAT port discovery on the matchmaker.
  newNonBlockingUdpSocket(host, port)

proc sendNatProbe*(sock: Socket, host: string, port: int, msg: NatProbeMsg) =
  ## Sends a raw UDP `NatProbeMsg` to `(host, port)`.
  sock.sendUdpPacket(host, port, msg)

proc pollNatProbes*(sock: Socket): seq[ReceivedNatProbe] =
  ## Drains all queued `NatProbeMsg` datagrams from `sock`.
  pollUdpPackets[NatProbeMsg](sock, MaxProbePacketBytes)
