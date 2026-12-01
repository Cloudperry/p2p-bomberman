## Matchmaker protocol: length-prefixed TCP control channel (`std/net`) and
## raw UDP NAT endpoint discovery using Nim 2.4 sum types.

import std/[nativesockets, net, oserrors, strformat]
import pkg/[chronicles, flatty/binny]
import ./[CompactFlatty, NetCommon]

export NetCommon

logScope:
  topics = "mm"

const
  MaxTcpFrameBytes* = 65_536
  MaxProbePacketBytes* = 256
  MinLobbySize* = 2
  MaxLobbySize* = 4

type
  MatchmakerMsg* = object ## Client-matchmaker TCP sum-type messages.
    case
    of FindGame:
      localHost*: string
      localPort*: int
      probeToken*: uint64
      lobbySize*: uint8
    of LeaveQueue, KeepAlive, StartHolePunch:
      discard
    of ProbeAck:
      externalAddr*: EndpointAddr
    of MatchFound:
      yourId*: int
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

proc decodeMatchmakerMsg(payload: string): MatchmakerMsg =
  var offset = 0
  payload.fromFlatty(offset, result)
  case result
  of MatchFound(yourId, peers):
    # Older matchmakers wrote a zero leader ID before the roster. The current
    # decoder reads that zero as an empty roster, leaving the real one unread.
    if peers.len == 0 and offset < payload.len:
      var legacyPeers: seq[PeerEndpoint]
      payload.fromFlatty(offset, legacyPeers)
      if legacyPeers.len notin MinLobbySize..MaxLobbySize:
        raise newException(FlattyError, "flatty: invalid legacy matchmaking roster size")
      result = MatchFound(yourId: yourId, peers: legacyPeers)
  else:
    discard
  if offset != payload.len:
    raise newException(
      FlattyError,
      fmt"flatty: trailing bytes after MatchmakerMsg ({payload.len - offset} extra bytes)",
    )

proc newTcpListenSocket*(host: string, port: int): Socket =
  ## Creates, binds, and listens on a non-blocking TCP server socket.
  result = newSocket(Domain.AF_INET, SockType.SOCK_STREAM, Protocol.IPPROTO_TCP, buffered = false)
  # On POSIX, `SO_REUSEADDR` allows rebinding ports in `TIME_WAIT` while preventing
  # duplicate live listeners. On Windows, `SO_REUSEADDR` allows a second process to
  # bind an already-active TCP port, while `TIME_WAIT` rebinding already works without it.
  when not defined(windows):
    result.setSockOpt(OptReuseAddr, true)
  result.getFd().setBlocking(false)
  result.bindAddr(Port(port), host)
  result.listen()

proc connectTcpMatchmaker*(host: string, port: int, connId = 1'u32): TcpMatchConn =
  ## Connects a TCP socket to the matchmaker and switches it to non-blocking mode.
  # TODO: `sock.connect` is blocking on the main UI thread. On Windows, connecting to a
  # closed localhost port retries SYN and blocks for ~2s (and ~21s for an unreachable
  # remote host), freezing the Raylib/ImGui window during reconnects. Switch to a
  # non-blocking connect (with readiness polling) or run networking off the UI thread.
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
  # Check readiness before `acceptAddr` to avoid throwing on every idle tick and
  # to work around Nim's `nativesockets.accept` clobbering `WSAEWOULDBLOCK` with
  # `WSAENOTSOCK` on Windows when `inheritable = false`.
  var readFds = @[listenSock.getFd()]
  if selectRead(readFds, 0) <= 0:
    return nil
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
  except OSError as e:
    let err = e.errorCode.OSErrorCode
    if not isWouldBlock(err) and not isInterrupted(err):
      warn "TCP accept failed", errCode = e.errorCode, err = e.msg
    result = nil

proc sendMsg*(conn: TcpMatchConn, msg: MatchmakerMsg): bool {.discardable.} =
  ## Sends a length-framed `MatchmakerMsg` over TCP. Marks `conn` closed on fatal error.
  if conn == nil or conn.closed or conn.socket == nil:
    return false
  let frame = msg.encode()
  try:
    # `flags = {}` disables `SafeDisconn` so peer disconnects (`WSAECONNRESET`/
    # `WSAECONNABORTED` on Windows, `ECONNRESET`/`EPIPE` on POSIX) raise `OSError`
    # and mark `conn` closed. High-level `send` internally retries `EINTR`/`EAGAIN`/
    # `EWOULDBLOCK` and `WSAEINTR`/`WSAEWOULDBLOCK` up to `maxRetries`.
    # TODO: If `TcpMatchConn` is later reused for large or high-throughput traffic,
    # buffer unsent bytes in a per-connection TX queue instead of relying on `send`'s
    # retry loop and closing `conn` if the OS send buffer stays full.
    conn.socket.send(frame, flags = {})
    result = true
  except OSError:
    conn.close()
    result = false

proc pollMsgs*(conn: TcpMatchConn): seq[MatchmakerMsg] =
  ## Reads available bytes from `conn` and returns all complete `MatchmakerMsg` frames.
  ## Invalid or malformed frames are logged and rejected.
  if conn == nil or conn.closed or conn.socket == nil:
    return
  var chunk = newStringOfCap(4096)
  while true:
    try:
      # `flags = {}` disables `SafeDisconn` so abrupt peer resets (`WSAECONNRESET`/
      # `WSAECONNABORTED`/`WSAENETRESET` on Windows, `ECONNRESET`/`EPIPE` on POSIX)
      # raise `OSError` with `e.errorCode` rather than returning `-1`.
      let n = conn.socket.recv(chunk, 4096, flags = {})
      if n == 0:
        conn.close()
        break
      conn.rxBuf.add(chunk)
    except OSError as e:
      let err = e.errorCode.OSErrorCode
      if isInterrupted(err):
        continue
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

proc pollNatProbes*(sock: Socket): seq[ReceivedNatProbe] =
  ## Drains all queued `NatProbeMsg` datagrams from `sock`.
  pollUdpPackets[NatProbeMsg](sock, MaxProbePacketBytes)
