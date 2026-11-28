## Client-side networking session for TCP matchmaking, UDP NAT probing,
## ICE-style P2P hole punching, and lockstep tick input synchronization.
##
## Emits `NetEvent`s rather than mutating `GameSim` directly so `GameClient`
## remains the single owner of simulation state and lifecycle.

import std/[math, monotimes, random, sequtils, strformat, strutils, tables]
import pkg/chronicles
import ./[NetCommon, MatchmakerProtocol, PeerProtocol, GameSimulation, Input]

export monotonicNowSec, MinLobbySize, MaxLobbySize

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
    Idle
    Searching
    HolePunching
    Playing

  NetEvent* = object ## Simulation lifecycle and lockstep events emitted by `updateNetwork`.
    case
    of MatchStarted:
      playerIds*: seq[int]
    of StateSynced:
      sim*: GameSim
    of SyncRequested:
      discard
    of TickReady:
      inputs*: Table[int, TickInputs[ActionNames]]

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
    probeConfirmed*: bool
    lastProbeSent: float
    lastP2pKeepAlive: float
    lobbySize*: int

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
    queuedInputs: TickInputs[ActionNames]
    tickInputs: Table[uint64, Table[int, TickInputs[ActionNames]]]
    localChecksums: Table[uint64, uint64]

proc sendToPeerCandidates(ps: PeerSocket, status: PeerStatus, msg: PeerMsg) =
  ## Sends `msg` to the nominated active endpoint if known, or to all ICE candidates.
  if status.heardFromPeer and status.activeAddr.isValid():
    ps.socket.sendUdpPacket(status.activeAddr.host, status.activeAddr.port, msg)
  else:
    for cand in status.candidates:
      if cand.isValid():
        ps.socket.sendUdpPacket(cand.host, cand.port, msg)

proc observePeerAddress(
  status: var PeerStatus,
  peerId: int,
  sender: EndpointAddr,
  nowSec: float,
) =
  ## Records inbound traffic from `sender` and nominates it as the active endpoint for `peerId`.
  status.lastHeard = nowSec
  if not status.heardFromPeer or status.activeAddr != sender:
    info "Nominated peer endpoint", topics = "nat", peerId, endpoint = sender
    status.activeAddr = sender
  status.heardFromPeer = true
  if sender notin status.candidates:
    status.candidates.add(sender)

proc sendP2pProbe(net: var GameNet, nowSec: float) =
  net.lastProbeSent = nowSec
  net.peerSock.socket.sendUdpPacket(
    net.serverIp,
    net.probePort,
    NatProbeMsg(ProbeRegister(token: net.probeToken)),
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
      lobbySize: net.lobbySize.uint8,
      localHost: localHost,
      localPort: net.peerSock.boundPort,
      probeToken: net.probeToken,
    ))
    net.sendP2pProbe(nowSec)
  except CatchableError as e:
    warn "TCP connect to matchmaker failed", topics = "mm",
      server = fmt"{net.serverIp}:{net.serverPort}", err = e.msg
    net.serverConn = nil

proc initGameNet*(
  host: string,
  port: int,
  probePort = 0,
  p2pPort = 0,
): GameNet =
  ## Initializes the P2P UDP socket and matchmaker target in the `Idle` phase.
  let
    peerSock = initPeerSocket(port = p2pPort)
    resolvedIp = resolveIpv4(host)
    actualProbePort = if probePort > 0: probePort else: port
    seed = getMonoTime().ticks xor int64(peerSock.boundPort)
  result = GameNet(
    phase: Idle,
    rng: initRand(seed),
    serverHost: host,
    serverIp: resolvedIp,
    serverPort: port,
    probePort: actualProbePort,
    lobbySize: MinLobbySize,
    peerSock: peerSock,
  )
  info "Network initialized", topics = "mm", host, tcp = fmt"{resolvedIp}:{port}",
    udpProbePort = actualProbePort, localUdpPort = result.peerSock.boundPort

proc startMatchmaking*(
  net: var GameNet,
  lobbySize = MinLobbySize,
  nowSec = monotonicNowSec(),
) =
  ## Transitions from `Idle` to `Searching`, connects to the matchmaker, and enters the queue.
  if net.phase != Idle:
    return
  net.lobbySize = clamp(lobbySize, MinLobbySize, MaxLobbySize)
  net.phase = Searching
  net.searchingSince = nowSec
  net.readySent = false
  net.peers.clear()
  net.connectAndQueue(nowSec)
  info "Queued at matchmaker", topics = "mm", host = net.serverHost,
    tcp = fmt"{net.serverIp}:{net.serverPort}",
    udpProbePort = net.probePort, localUdpPort = net.peerSock.boundPort,
    lobbySize = net.lobbySize

proc leaveQueue*(net: var GameNet) =
  ## Leaves the matchmaking queue while `Searching`, closes the matchmaker TCP connection,
  ## and returns to `Idle`.
  if net.phase != Searching:
    return
  if net.serverConn != nil:
    if not net.serverConn.closed:
      net.serverConn.sendMsg(LeaveQueue())
    net.serverConn.close()
    net.serverConn = nil
  net.probeConfirmed = false
  net.probeToken = 0
  net.readySent = false
  net.phase = Idle
  info "Left matchmaking queue", topics = "mm", host = net.serverHost,
    tcp = fmt"{net.serverIp}:{net.serverPort}"

proc close*(net: var GameNet) =
  ## Closes both the P2P UDP socket and the matchmaker TCP connection if open.
  net.peerSock.close()
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil

proc handshakedPeerCount*(net: GameNet): int =
  ## Returns the number of remote peers that have completed a two-way P2P handshake.
  net.peers.values.toSeq.countIt(it.recvHandshake and it.ackHandshake)

proc allPeersHandshaked*(net: GameNet): bool =
  ## Returns true when all remote peers in the lobby have completed P2P handshakes.
  net.peers.len > 0 and net.peers.values.toSeq.allIt(it.recvHandshake and it.ackHandshake)

proc averagePingMs*(net: GameNet): float =
  ## Returns the average round-trip handshake ping in milliseconds across all peers.
  if net.peers.len == 0:
    return 0.0
  net.peers.values.toSeq.mapIt(it.pingMs).sum() / net.peers.len.float

proc broadcastToPeers*(net: GameNet, msg: PeerMsg) =
  ## Sends `msg` to the active endpoint of every peer in the match.
  for status in net.peers.values:
    if status.activeAddr.isValid():
      net.peerSock.socket.sendUdpPacket(status.activeAddr.host, status.activeAddr.port, msg)

proc recordChecksum*(net: var GameNet, tick: uint64, checksum: uint64) =
  ## Records the local simulation checksum at `tick` for leader desync detection.
  ## Store the pre-step checksum under `sim.simTick` so `localChecksums[T]` always
  ## matches the checksum peers send in `PeerInput(lastTick: T)`.
  net.localChecksums[tick] = checksum

proc broadcastSyncState*(net: GameNet, sim: GameSim) =
  ## Broadcasts an authoritative `SyncState` snapshot of `sim` to all peers.
  net.broadcastToPeers(SyncState(
    senderId: net.myId,
    sim: sim,
  ))

proc allInputsReadyForCurrentTick(net: GameNet, simTick: uint64): bool =
  if simTick notin net.tickInputs:
    return false
  let inputsForTick = net.tickInputs[simTick]
  net.myId in inputsForTick and net.peers.keys.toSeq.allIt(it in inputsForTick)

proc updateMatchmaking(
  net: var GameNet,
  nowSec: float,
  events: var seq[NetEvent],
) =
  if net.serverConn == nil or net.serverConn.closed:
    if net.serverConn != nil and net.serverConn.closed:
      warn "Lost TCP connection to matchmaker; retrying", topics = "mm", phase = net.phase
      net.serverConn = nil
      net.probeConfirmed = false
      if net.phase == HolePunching:
        net.phase = Searching
        net.readySent = false
        net.peers.clear()
    if net.phase == Searching and nowSec - net.lastConnectAttempt >= ReconnectInterval:
      info "Reconnecting to matchmaker", topics = "mm", server = fmt"{net.serverHost}:{net.serverPort}"
      net.connectAndQueue(nowSec)
    return

  for msg in net.serverConn.pollMsgs():
    case msg
    of KeepAlive:
      discard

    of ProbeAck(externalAddr):
      if not net.probeConfirmed:
        info "External UDP endpoint confirmed by matchmaker", topics = "nat",
          externalAddr, localUdpPort = net.peerSock.boundPort
      net.probeConfirmed = true

    of MatchFound(yourId, leaderId, peers):
      net.myId = yourId
      net.leaderId = leaderId
      net.peers.clear()
      net.queuedInputs.setLen(0)
      net.tickInputs.clear()
      net.localChecksums.clear()
      # Note: `sim.simTick` is only reset on `MatchStarted`. If rematch / play-again
      # support is added later, reset `sim.simTick = 0` here too so `handlePeerPackets`
      # (`if lastTick >= activeTick`) doesn't drop early tick-0 inputs during `HolePunching`.
      for ep in peers.filterIt(it.id != net.myId):
        let cands = ep.candidateAddrs()
        let primary = if cands.len > 0: cands[0] else: ep.publicAddr
        net.peers[ep.id] = PeerStatus(
          candidates: cands,
          activeAddr: primary,
          lastHeard: nowSec,
        )
        info "Peer candidates received", topics = "nat", peerId = ep.id,
          candidates = cands.mapIt($it).join(", ")
      info "Match found", topics = "mm", myId = net.myId, peerCount = net.peers.len

    of StartHolePunch:
      net.phase = HolePunching
      net.holePunchStartedAt = nowSec
      net.lastPunchSent = nowSec - HolePunchInterval
      info "Starting ICE-style P2P hole punching", topics = "nat",
        playerId = net.myId, localUdpPort = net.peerSock.boundPort

    of StartGame(startLeaderId, leaderOrder):
      net.leaderId = startLeaderId
      net.leaderOrder = leaderOrder
      net.queuedInputs.setLen(0)
      net.tickAccum = 0.0
      net.sentLocalTick = false
      net.phase = Playing
      let elapsed = nowSec - net.holePunchStartedAt
      info "Match started", topics = "mm", elapsed = fmt"{elapsed:.2f}s",
        playerId = net.myId, leaderId = net.leaderId, order = net.leaderOrder
      net.serverConn.close()
      net.serverConn = nil
      events.add NetEvent(MatchStarted(playerIds: net.myId & net.peers.keys.toSeq))
      return

    of FindGame, LeaveQueue, PeerReady:
      discard

  if net.serverConn != nil and not net.serverConn.closed:
    if net.phase == Searching:
      if not net.probeConfirmed and nowSec - net.lastProbeSent >= ProbeRetryInterval:
        net.sendP2pProbe(nowSec)
      elif net.probeConfirmed and nowSec - net.lastP2pKeepAlive >= P2pKeepAliveInterval:
        net.lastP2pKeepAlive = nowSec
        net.peerSock.socket.sendUdpPacket(
          net.serverIp,
          net.probePort,
          NatProbeMsg(ProbeKeepAlive()),
        )

    if nowSec - net.lastKeepAliveSent >= KeepAliveInterval:
      net.lastKeepAliveSent = nowSec
      net.serverConn.sendMsg(KeepAlive())

proc pruneTicksBefore[V](t: var Table[uint64, V], minTick: uint64) =
  let stale = t.keys.toSeq.filterIt(it < minTick)
  for k in stale:
    t.del(k)

proc handlePeerPackets(
  net: var GameNet,
  activeTick: var uint64,
  activeChecksum: var uint64,
  nowSec: float,
  events: var seq[NetEvent],
) =
  var syncRequested = false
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
          let target = net.peers[sid].activeAddr
          if target.isValid():
            net.peerSock.socket.sendUdpPacket(
              target.host,
              target.port,
              PeerMsg(Handshake(
                senderId: net.myId,
                ack: true,
                timestamp: timestamp,
              )),
            )
        else:
          net.peers[sid].ackHandshake = true
          net.peers[sid].pingMs = max(0.0, (nowSec - timestamp) * 1000.0)

    of PeerInput(lastTick, inputs, stateChecksum):
      if sid in net.peers:
        if lastTick >= activeTick:
          if lastTick notin net.tickInputs:
            net.tickInputs[lastTick] = default(Table[int, TickInputs[ActionNames]])
          net.tickInputs[lastTick][sid] = inputs

        if net.myId == net.leaderId and lastTick in net.localChecksums:
          let localChecksum = net.localChecksums[lastTick]
          if stateChecksum != localChecksum:
            warn "Checksum mismatch detected; broadcasting SyncState", topics = "sync",
              peerId = sid, tick = lastTick, leaderTick = activeTick,
              peerChecksum = fmt"0x{stateChecksum:016x}",
              localChecksum = fmt"0x{localChecksum:016x}"
            # Note: `SyncRequested` is emitted before `TickReady`, so `GameClient`
            # broadcasts pre-step tick `T` (about to advance to `T + 1`). See the
            # `SyncState` handler below for how this interacts with follower recovery.
            if not syncRequested:
              syncRequested = true
              events.add NetEvent(SyncRequested())

    of SyncState(syncedSim):
      # Known limitation: when leader and follower stay in lockstep, the leader's
      # `PeerInput(T)` is sent before `SyncState(T)` and typically advances the
      # follower to `T + 1` before `SyncState(T)` arrives, causing
      # `syncedSim.simTick >= activeTick` (`T >= T + 1`) to reject the resync.
      # Fixing this properly requires either gating on a monotonic sync sequence
      # (allowing rollback from `T + 1` to `T` while ignoring stale/reordered
      # `SyncState` packets) or broadcasting post-step state aligned with peers.
      if net.myId != net.leaderId and syncedSim.simTick >= activeTick:
        let syncedChecksum = syncedSim.currentChecksum()
        warn "Applying SyncState from leader", topics = "sync",
          leaderId = sid, localTick = activeTick, syncedTick = syncedSim.simTick,
          localChecksum = fmt"0x{activeChecksum:016x}",
          syncedChecksum = fmt"0x{syncedChecksum:016x}"
        activeTick = syncedSim.simTick
        activeChecksum = syncedChecksum
        net.queuedInputs.setLen(0)
        net.tickInputs.pruneTicksBefore(activeTick)
        net.localChecksums.pruneTicksBefore(activeTick)
        net.localChecksums[activeTick] = activeChecksum
        net.tickAccum = 0.0
        net.sentLocalTick = false
        events.add NetEvent(StateSynced(sim: syncedSim))

proc updateHolePunching(net: var GameNet, nowSec: float) =
  if nowSec - net.lastPunchSent >= HolePunchInterval:
    net.lastPunchSent = nowSec
    for status in net.peers.values:
      if not (status.recvHandshake and status.ackHandshake):
        for cand in status.candidates:
          if cand.isValid():
            net.peerSock.socket.sendUdpPacket(
              cand.host,
              cand.port,
              PeerMsg(HolePunch(senderId: net.myId)),
            )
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
    info "P2P handshakes complete, sending PeerReady", topics = "nat", avgPingMs = fmt"{avgPing:.1f}ms"
    net.serverConn.sendMsg(PeerReady(avgPingMs: avgPing))

proc updatePlaying(
  net: var GameNet,
  activeTick: uint64,
  activeChecksum: uint64,
  frameInputs: TickInputs[ActionNames],
  dt: float,
  nowSec: float,
  events: var seq[NetEvent],
) =
  for action in frameInputs:
    net.queuedInputs.addOrReplace(action)

  net.tickAccum += dt
  if not net.sentLocalTick and net.tickAccum >= TickInterval:
    net.tickAccum -= TickInterval
    let localInputs = move net.queuedInputs
    net.queuedInputs.setLen(0)

    if activeTick notin net.tickInputs:
      net.tickInputs[activeTick] = default(Table[int, TickInputs[ActionNames]])
    net.tickInputs[activeTick][net.myId] = localInputs
    net.sentLocalTick = true
    net.waitForInputsSince = nowSec
    net.lastInputResend = nowSec

    net.broadcastToPeers(PeerInput(
      senderId: net.myId,
      lastTick: activeTick,
      inputs: localInputs,
      stateChecksum: activeChecksum,
    ))

  if net.sentLocalTick:
    let allReady = net.allInputsReadyForCurrentTick(activeTick)
    if allReady or (nowSec - net.waitForInputsSince >= TickFallbackTimeout):
      if not allReady:
        warn "Tick fallback timeout; stepping without all peer inputs", topics = "sync",
          tick = activeTick,
          receivedFrom = net.tickInputs.getOrDefault(activeTick).keys.toSeq
      let
        completedTick = activeTick
        inputsForTick = net.tickInputs.getOrDefault(completedTick)
      if completedTick >= 32:
        net.localChecksums.del(completedTick - 32)
      net.tickInputs.del(completedTick)
      net.sentLocalTick = false
      events.add NetEvent(TickReady(inputs: inputsForTick))
    elif nowSec - net.lastInputResend >= InputResendInterval:
      net.lastInputResend = nowSec
      let resendInputs = net.tickInputs.getOrDefault(activeTick).getOrDefault(net.myId)
      net.broadcastToPeers(PeerInput(
        senderId: net.myId,
        lastTick: activeTick,
        inputs: resendInputs,
        stateChecksum: activeChecksum,
      ))

proc updateNetwork*(
  net: var GameNet,
  simTick: uint64,
  simChecksum: uint64,
  frameInputs: TickInputs[ActionNames],
  dt: float,
  nowSec = monotonicNowSec(),
): seq[NetEvent] =
  ## Polls UDP P2P packets and advances matchmaking, hole punching, or lockstep
  ## tick synchronization. Accumulates per-render-frame `frameInputs` until the
  ## next lockstep tick and returns `NetEvent`s for the caller to apply to `GameSim`.
  var
    activeTick = simTick
    activeChecksum = simChecksum
  net.handlePeerPackets(activeTick, activeChecksum, nowSec, result)
  case net.phase
  of Idle:
    discard
  of Searching:
    net.updateMatchmaking(nowSec, result)
  of HolePunching:
    net.updateHolePunching(nowSec)
    net.updateMatchmaking(nowSec, result)
  of Playing:
    net.updatePlaying(activeTick, activeChecksum, frameInputs, dt, nowSec, result)
