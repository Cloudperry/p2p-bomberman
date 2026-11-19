## Shared UDP endpoint types, IPv4 resolution, and non-blocking UDP socket
## send/poll helpers used by both `MatchmakerProtocol` and `PeerProtocol`.

import std/[nativesockets, net, strformat]
import pkg/flatty

export Socket, close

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
  var
    buf = newStringOfCap(maxPacketBytes)
    srcHost = ""
    srcPort = Port(0)
  while true:
    try:
      let n = sock.recvFrom(buf, maxPacketBytes, srcHost, srcPort)
      if n <= 0:
        break
      try:
        result.add(ReceivedUdpPacket[M](
          sender: EndpointAddr(host: srcHost, port: srcPort.int),
          msg: fromFlatty(buf, M),
        ))
      except CatchableError, Defect:
        discard
    except OSError:
      break
