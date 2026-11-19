## Shared UDP endpoint types, IPv4 resolution, and non-blocking UDP socket
## send/poll helpers used by both `MatchmakerProtocol` and `PeerProtocol`.

import std/[monotimes, nativesockets, net, strformat, times]
import pkg/[chronicles, flatty]

export Socket, close, FlattyError

logScope:
  topics = "net"

let monoStart = getMonoTime()
var flattyGuardInitialized {.threadvar.}: bool

type
  EndpointAddr* = object ## Host and UDP port endpoint.
    host*: string
    port*: int

  PeerEndpoint* = object ## Assigned peer ID with both public and LAN UDP candidates.
    id*: int
    publicAddr*: EndpointAddr
    localAddr*: EndpointAddr

  ReceivedUdpPacket*[M] = object ## Decoded UDP datagram paired with its sender address.
    sender*: EndpointAddr
    msg*: M

proc monotonicNowSec*(): float =
  ## Returns monotonic elapsed seconds since process start for timers and RTT.
  ## Immune to system wall-clock jumps.
  inNanoseconds(getMonoTime() - monoStart).float / 1_000_000_000.0

func `$`*(ep: EndpointAddr): string =
  fmt"{ep.host}:{ep.port}"

func isValid*(ep: EndpointAddr): bool =
  ## Returns true when `ep` has a routable host string and valid UDP port number.
  ep.host.len > 0 and ep.host != "0.0.0.0" and ep.port in 1..65535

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

proc candidateAddrs*(peer: PeerEndpoint): seq[EndpointAddr] =
  ## Returns deduplicated UDP candidate endpoints (public and LAN) for `peer`.
  if peer.publicAddr.isValid():
    result.add(peer.publicAddr)
  if peer.localAddr.isValid() and peer.localAddr != peer.publicAddr:
    result.add(peer.localAddr)

proc decodeFlattyExact*[T](data: string, _: typedesc[T]): T =
  ## Deserializes `T` from `data`, ensuring the entire buffer is consumed.
  ## Raises `FlattyError` on invalid counts/discriminators or trailing bytes,
  ## and `IndexDefect` if the buffer is truncated mid-field.
  if not flattyGuardInitialized:
    discard fromFlatty("\0", uint8)
    flattyGuardInitialized = true
  var i = 0
  data.fromFlatty(i, result)
  if i != data.len:
    raise newException(
      FlattyError,
      fmt"flatty: trailing bytes after {$T} ({data.len - i} extra bytes)",
    )

proc logInvalidUdpPacket(
  msgType: string,
  sender: EndpointAddr,
  bytes: int,
  err: string,
  truncated: bool,
) =
  if truncated:
    error "Rejected truncated/malformed UDP packet", msgType, sender, bytes, err
  else:
    error "Rejected invalid UDP packet", msgType, sender, bytes, err

proc newNonBlockingUdpSocket*(host = "0.0.0.0", port = 0): Socket =
  ## Opens and binds a non-blocking IPv4 UDP socket. Uses an ephemeral port if `port == 0`.
  result = newSocket(
    Domain.AF_INET, SockType.SOCK_DGRAM, Protocol.IPPROTO_UDP, buffered = false
  )
  result.getFd().setBlocking(false)
  result.bindAddr(Port(port), host)

proc sendUdpPacket*[M](sock: Socket, host: string, port: int, msg: M) =
  ## Serializes `msg` with `flatty` and sends it as a raw UDP datagram to `(host, port)`.
  if host.len == 0 or host == "0.0.0.0" or port notin 1..65535:
    return
  try:
    sock.sendTo(host, Port(port), toFlatty(msg))
  except OSError:
    discard

proc sendUdpPacket*[M](sock: Socket, target: EndpointAddr, msg: M) =
  ## Serializes `msg` with `flatty` and sends it as a raw UDP datagram to `target`.
  if target.isValid():
    sock.sendUdpPacket(target.host, target.port, msg)

proc pollUdpPackets*[M](sock: Socket, maxPacketBytes: int): seq[ReceivedUdpPacket[M]] =
  ## Drains all queued UDP datagrams from `sock` and deserializes each as `M`.
  ## Invalid or malformed datagrams are logged and rejected.
  var
    buf = newStringOfCap(maxPacketBytes)
    srcHost = ""
    srcPort = Port(0)
  while true:
    try:
      let n = sock.recvFrom(buf, maxPacketBytes, srcHost, srcPort)
      if n <= 0:
        break
      let sender = EndpointAddr(host: srcHost, port: srcPort.int)
      try:
        result.add(ReceivedUdpPacket[M](
          sender: sender,
          msg: decodeFlattyExact(buf, M),
        ))
      except CatchableError as e:
        logInvalidUdpPacket($M, sender, buf.len, e.msg, truncated = false)
      except Defect as d:
        logInvalidUdpPacket($M, sender, buf.len, d.msg, truncated = true)
    except OSError:
      break
