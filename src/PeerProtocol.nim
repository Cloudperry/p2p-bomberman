## Peer-to-peer raw UDP protocol for NAT hole punching, handshakes, and
## grid-based gameplay synchronization using Nim 2.4 sum types.

import std/net
import ./[NetCommon, Input, GameSimulation]
from ./CompactFlatty import VarUInt64

export NetCommon, VarUInt64

const
  MaxUdpPacketBytes* = 1400

type
  PeerMsg* = object ## Peer-to-peer sum-type messages sent over raw UDP.
    senderId*: int
    case
    of HolePunch:
      discard
    of Handshake:
      ack*: bool
      timestamp*: float
    of PeerInput:
      lastTick*: uint64
      inputs*: TickInputs[ActionNames]
      stateChecksum*: uint64
      announcedLeaderTerm*: VarUInt64 ## Zero for regular input, positive when claiming leadership.
    of SyncState:
      syncSeq*: uint64
      sim*: GameSim
      syncLeaderTerm*: VarUInt64

  ReceivedPeerPacket* = ReceivedUdpPacket[PeerMsg]

  PeerSocket* = object ## Non-blocking raw UDP socket bound for P2P traffic.
    socket*: Socket
    boundPort*: int

proc initPeerSocket*(port = 0, host = "0.0.0.0"): PeerSocket =
  ## Opens and binds a non-blocking UDP socket. Uses an ephemeral port if `port == 0`.
  let sock = newNonBlockingUdpSocket(host, port)
  let (_, localPort) = sock.getLocalAddr()
  result = PeerSocket(socket: sock, boundPort: localPort.int)

proc close*(ps: var PeerSocket) =
  ## Closes the underlying UDP socket if open.
  if ps.socket != nil:
    ps.socket.close()
    ps.socket = nil

proc pollPeerPackets*(ps: PeerSocket): seq[ReceivedPeerPacket] =
  ## Drains all queued `PeerMsg` UDP datagrams from the non-blocking socket.
  pollUdpPackets[PeerMsg](ps.socket, MaxUdpPacketBytes)
