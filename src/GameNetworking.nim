## Client-side networking session for TCP matchmaking, UDP NAT probing,
## ICE-style P2P hole punching, and lockstep tick input synchronization.

import std/[monotimes, random, strformat, strutils, tables, times]
import pkg/vmath
import ./[NetCommon, MatchmakerProtocol, PeerProtocol, GameSimulation]

const
  KeepAliveInterval* = 4.0
  ProbeRetryInterval* = 0.25
  P2pKeepAliveInterval* = 5.0
  ReconnectInterval* = 2.0
  HolePunchInterval* = 0.12
  InputResendInterval* = 0.05
  TickFallbackTimeout* = 0.50

type
  NetPhase* = enum
    Searching
    HolePunching
    Playing

  PeerStatus* = object ## ICE candidate endpoints and handshake state for a remote peer.
    candidates*: seq[EndpointAddr]
    activeAddr*: EndpointAddr
    heardFromPeer*: bool
    recvHandshake*: bool
    ackHandshake*: bool
    pingMs*: float
    lastHeard*: float

  GameNet* = object ## Client networking state across matchmaking, hole punching, and gameplay.
    phase*: NetPhase
    rng: Rand

    # Matchmaking (TCP + UDP NAT probe)
    serverHost*: string
    serverIp*: string
    serverPort*: int
    probePort*: int
    serverConn*: TcpMatchConn
    readySent: bool
    searchingSince*: float
    lastKeepAliveSent: float
    lastConnectAttempt: float
    probeToken: uint64
    probeConfirmed: bool
    lastProbeSent: float
    lastP2pKeepAlive: float

    # P2P raw UDP (PeerProtocol)
    peerSock*: PeerSocket
    myId*: int
    leaderId*: int
    leaderOrder*: seq[int]
    peers*: Table[int, PeerStatus]
    lastPunchSent: float
    holePunchStartedAt: float

    # Lockstep tick synchronization
    sentLocalTick*: bool
    tickAccum*: float
    waitForInputsSince: float
    lastInputResend: float
    tickInputs: Table[uint64, Table[int, IVec2]]
    sentInputs: Table[uint64, IVec2]
    localChecksums: Table[uint64, uint64]

proc sendToPeerCandidates(ps: PeerSocket, status: PeerStatus, msg: PeerMsg) =
  ## Sends `msg` to the nominated active endpoint if known, or to all ICE candidates.
  if status.heardFromPeer and status.activeAddr.isValid():
    ps.sendPeerMsg(status.activeAddr, msg)
  else:
    for cand in status.candidates:
      ps.sendPeerMsg(cand, msg)

proc observePeerAddress(
  status: var PeerStatus,
  peerId: int,
  sender: EndpointAddr,
  nowSec: float,
) =
  ## Records inbound traffic from `sender` and nominates it as the active endpoint for `peerId`.
  status.lastHeard = nowSec
  if not status.heardFromPeer or status.activeAddr != sender:
    echo fmt"[NAT] Peer {peerId} nominated endpoint {sender.host}:{sender.port}"
    status.activeAddr = sender
  status.heardFromPeer = true
  if sender notin status.candidates:
    status.candidates.add(sender)

proc sendP2pProbe(net: var GameNet, nowSec: float) =
  net.lastProbeSent = nowSec
  net.peerSock.socket.sendNatProbe(
    net.serverIp,
    net.probePort,
    ProbeRegister(token: net.probeToken),
  )

proc connectAndQueue*(net: var GameNet, nowSec: float) =
  ## Connects (or reconnects) the TCP control channel to the matchmaker and registers a UDP probe.
  net.lastConnectAttempt = nowSec
  net.lastKeepAliveSent = nowSec
  net.lastP2pKeepAlive = nowSec
  net.probeToken = net.rng.rand(1'u64 .. uint64.high)
  net.probeConfirmed = false
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil
  try:
    net.serverConn = connectTcpMatchmaker(net.serverIp, net.serverPort)
    let localHost = net.serverConn.localHostIp()
    net.serverConn.sendMsg(FindGame(
      localHost: localHost,
      localPort: net.peerSock.boundPort,
      probeToken: net.probeToken,
    ))
    net.sendP2pProbe(nowSec)
  except CatchableError as e:
    echo fmt"[MM] TCP connect to {net.serverIp}:{net.serverPort} failed: {e.msg}"
    net.serverConn = nil

proc initGameNet*(
  host: string,
  port: int,
  probePort = 0,
  p2pPort = 0,
  nowSec = epochTime(),
): GameNet =
  ## Initializes the P2P UDP socket and queues at the matchmaker.
  let
    peerSock = initPeerSocket(port = p2pPort)
    resolvedIp = resolveIpv4(host)
    actualProbePort = if probePort > 0: probePort else: port
    seed = getMonoTime().ticks xor int64(peerSock.boundPort)
  result = GameNet(
    phase: Searching,
    rng: initRand(seed),
    serverHost: host,
    serverIp: resolvedIp,
    serverPort: port,
    probePort: actualProbePort,
    searchingSince: nowSec,
    peerSock: peerSock,
  )
  result.connectAndQueue(nowSec)
  echo fmt"[MM] Queued at matchmaker TCP {host} ({resolvedIp}):{port}, UDP probe :{actualProbePort} (local UDP :{result.peerSock.boundPort})"

proc close*(net: var GameNet) =
  ## Closes both the P2P UDP socket and the matchmaker TCP connection if open.
  net.peerSock.close()
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil

proc handshakedPeerCount*(net: GameNet): int =
  ## Returns the number of remote peers that have completed a two-way P2P handshake.
  for status in net.peers.values:
    if status.recvHandshake and status.ackHandshake:
      inc result

proc allPeersHandshaked*(net: GameNet): bool =
  ## Returns true when all remote peers in the lobby have completed P2P handshakes.
  net.peers.len > 0 and net.handshakedPeerCount() == net.peers.len

proc averagePingMs*(net: GameNet): float =
  ## Returns the average round-trip handshake ping in milliseconds across all peers.
  if net.peers.len == 0:
    return 0.0
  var total = 0.0
  for status in net.peers.values:
    total += status.pingMs
  total / net.peers.len.float

proc broadcastToPeers*(net: GameNet, msg: PeerMsg) =
  ## Sends `msg` to the active endpoint of every peer in the match.
  for status in net.peers.values:
    net.peerSock.sendPeerMsg(status.activeAddr, msg)

proc allInputsReadyForCurrentTick(net: GameNet, simTick: uint64): bool =
  if simTick notin net.tickInputs:
    return false
  let inputsForTick = net.tickInputs[simTick]
  if net.myId notin inputsForTick:
    return false
  for peerId in net.peers.keys:
    if peerId notin inputsForTick:
      return false
  true

proc updateMatchmaking(net: var GameNet, sim: var GameSim, nowSec: float) =
  if net.serverConn == nil or net.serverConn.closed:
    if net.serverConn != nil and net.serverConn.closed:
      echo fmt"[MM] Lost TCP connection to matchmaker (phase={net.phase}); retrying..."
      net.serverConn = nil
      net.probeConfirmed = false
      if net.phase == HolePunching:
        net.phase = Searching
        net.readySent = false
        net.peers.clear()
    if net.phase == Searching and nowSec - net.lastConnectAttempt >= ReconnectInterval:
      echo fmt"[MM] Reconnecting to matchmaker {net.serverHost}:{net.serverPort}..."
      net.connectAndQueue(nowSec)
    return

  for msg in net.serverConn.pollMsgs():
    case msg
    of KeepAlive:
      discard

    of ProbeAck(externalAddr):
      if not net.probeConfirmed:
        echo fmt"[NAT] External UDP endpoint confirmed by matchmaker: {externalAddr.host}:{externalAddr.port} (local=:{net.peerSock.boundPort})"
      net.probeConfirmed = true

    of MatchFound(yourId, leaderId, peers):
      net.myId = yourId
      net.leaderId = leaderId
      net.peers.clear()
      net.tickInputs.clear()
      net.sentInputs.clear()
      net.localChecksums.clear()
      for ep in peers:
        if ep.id != net.myId:
          let cands = ep.candidateAddrs()
          let primary = if cands.len > 0: cands[0] else: ep.publicAddr
          net.peers[ep.id] = PeerStatus(
            candidates: cands,
            activeAddr: primary,
            lastHeard: nowSec,
          )
          var candStrs: seq[string]
          for c in cands:
            candStrs.add(fmt"{c.host}:{c.port}")
          let joinedCands = candStrs.join(", ")
          echo fmt"[NAT] Peer {ep.id} candidates: {joinedCands}"
      echo fmt"[MM] Match found: myId={net.myId}, peers={net.peers.len}"

    of StartHolePunch:
      net.phase = HolePunching
      net.holePunchStartedAt = nowSec
      net.lastPunchSent = 0.0
      echo fmt"[NAT] Starting ICE-style P2P hole punching (player={net.myId}, localPort={net.peerSock.boundPort})"

    of StartGame(startLeaderId, leaderOrder):
      net.leaderId = startLeaderId
      net.leaderOrder = leaderOrder
      var playerIds = @[net.myId]
      for peerId in net.peers.keys:
        playerIds.add(peerId)
      sim.initSimulation(playerIds)
      net.tickAccum = 0.0
      net.sentLocalTick = false
      net.phase = Playing
      let elapsed = nowSec - net.holePunchStartedAt
      echo fmt"[MM] Match started in {elapsed:.2f}s! player={net.myId}, leader={net.leaderId}, order={net.leaderOrder}"
      net.serverConn.close()
      net.serverConn = nil
      return

    of FindGame, LeaveQueue, PeerReady:
      discard

  if net.serverConn != nil and not net.serverConn.closed:
    if net.phase == Searching:
      if not net.probeConfirmed and nowSec - net.lastProbeSent >= ProbeRetryInterval:
        net.sendP2pProbe(nowSec)
      elif net.probeConfirmed and nowSec - net.lastP2pKeepAlive >= P2pKeepAliveInterval:
        net.lastP2pKeepAlive = nowSec
        net.peerSock.socket.sendNatProbe(
          net.serverIp,
          net.probePort,
          ProbeKeepAlive(),
        )

    if nowSec - net.lastKeepAliveSent >= KeepAliveInterval:
      net.lastKeepAliveSent = nowSec
      net.serverConn.sendMsg(KeepAlive())

proc handlePeerPackets(net: var GameNet, sim: var GameSim, nowSec: float) =
  for pkt in net.peerSock.pollPeerPackets():
    let sid = pkt.msg.senderId
    if sid in net.peers:
      net.peers[sid].observePeerAddress(sid, pkt.sender, nowSec)

    case pkt.msg
    of HolePunch:
      discard

    of Handshake(ack, timestamp):
      if sid in net.peers:
        if not ack:
          net.peers[sid].recvHandshake = true
          net.peerSock.sendPeerMsg(
            net.peers[sid].activeAddr,
            Handshake(
              senderId: net.myId,
              ack: true,
              timestamp: timestamp,
            ),
          )
        else:
          net.peers[sid].ackHandshake = true
          net.peers[sid].pingMs = max(0.0, (nowSec - timestamp) * 1000.0)

    of PeerInput(tick, moveDir, stateChecksum):
      if sid in net.peers:
        if tick >= sim.simTick:
          if tick notin net.tickInputs:
            net.tickInputs[tick] = default(Table[int, IVec2])
          net.tickInputs[tick][sid] = moveDir

        if net.myId == net.leaderId and tick in net.localChecksums:
          if stateChecksum != net.localChecksums[tick]:
            net.broadcastToPeers(SyncState(
              senderId: net.myId,
              sim: sim,
            ))

    of SyncState(syncedSim):
      if net.myId != net.leaderId and syncedSim.simTick >= sim.simTick:
        sim = syncedSim
        net.sentLocalTick = false

proc updateHolePunching(net: var GameNet, nowSec: float) =
  if nowSec - net.lastPunchSent >= HolePunchInterval:
    net.lastPunchSent = nowSec
    for status in net.peers.values:
      if not (status.recvHandshake and status.ackHandshake):
        for cand in status.candidates:
          net.peerSock.sendPeerMsg(cand, HolePunch(senderId: net.myId))
        net.peerSock.sendToPeerCandidates(
          status,
          Handshake(
            senderId: net.myId,
            ack: false,
            timestamp: nowSec,
          ),
        )

  if not net.readySent and net.allPeersHandshaked() and
      net.serverConn != nil and not net.serverConn.closed:
    net.readySent = true
    let avgPing = net.averagePingMs()
    echo fmt"[NAT] P2P handshakes complete (avgPing={avgPing:.1f}ms), sending PeerReady"
    net.serverConn.sendMsg(PeerReady(avgPingMs: avgPing))

proc updatePlaying(
  net: var GameNet,
  sim: var GameSim,
  pendingMove: var IVec2,
  dt: float,
  nowSec: float,
) =
  net.tickAccum += dt
  if not net.sentLocalTick and net.tickAccum >= TickInterval:
    net.tickAccum -= TickInterval
    let moveDir = pendingMove
    pendingMove = ivec2(0, 0)

    if sim.simTick notin net.tickInputs:
      net.tickInputs[sim.simTick] = default(Table[int, IVec2])
    net.tickInputs[sim.simTick][net.myId] = moveDir
    net.sentInputs[sim.simTick] = moveDir
    net.sentLocalTick = true
    net.waitForInputsSince = nowSec
    net.lastInputResend = nowSec

    net.broadcastToPeers(PeerInput(
      senderId: net.myId,
      tick: sim.simTick,
      moveDir: moveDir,
      stateChecksum: sim.currentChecksum(),
    ))

  if net.sentLocalTick:
    if net.allInputsReadyForCurrentTick(sim.simTick) or
        (nowSec - net.waitForInputsSince >= TickFallbackTimeout):
      let
        completedTick = sim.simTick
        inputsForTick = net.tickInputs.getOrDefault(completedTick)
      sim.stepTick(inputsForTick)
      net.localChecksums[completedTick] = sim.currentChecksum()
      if completedTick >= 32:
        net.localChecksums.del(completedTick - 32)
        net.sentInputs.del(completedTick - 32)
      net.tickInputs.del(completedTick)
      net.sentLocalTick = false
    elif nowSec - net.lastInputResend >= InputResendInterval:
      net.lastInputResend = nowSec
      net.broadcastToPeers(PeerInput(
        senderId: net.myId,
        tick: sim.simTick,
        moveDir: net.sentInputs.getOrDefault(sim.simTick, ivec2(0, 0)),
        stateChecksum: sim.currentChecksum(),
      ))

proc updateNetwork*(
  net: var GameNet,
  sim: var GameSim,
  pendingMove: var IVec2,
  dt: float,
  nowSec = epochTime(),
) =
  ## Polls UDP P2P packets and advances matchmaking, hole punching, or lockstep simulation ticks.
  net.handlePeerPackets(sim, nowSec)
  case net.phase
  of Searching:
    net.updateMatchmaking(sim, nowSec)
  of HolePunching:
    net.updateHolePunching(nowSec)
    net.updateMatchmaking(sim, nowSec)
  of Playing:
    net.updatePlaying(sim, pendingMove, dt, nowSec)
