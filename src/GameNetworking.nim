## Client-side networking session for TCP matchmaking, UDP NAT probing,
## ICE-style P2P hole punching, and lockstep tick input synchronization.
##
## Emits `NetEvent`s rather than mutating `GameSim` directly so `GameClient`
## remains the single owner of simulation state and lifecycle.

import std/[monotimes, random, sequtils, strformat, strutils, tables]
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
  PeerDisconnectTimeout = 0.50
  DisconnectGracePeriod = 10.0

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
    of PeerExpired:
      peerId*: int
    of StateSynced:
      sim*: GameSim
    of SyncRequested:
      discard
    of TickReady:
      inputs*: Table[int, TickInputs[ActionNames]]

  PeerConnectionState {.pure.} = enum
    Responsive
    Disconnected

  PeerStatus* = object ## Endpoint, handshake, and liveness state for a remote peer.
    candidates*: seq[EndpointAddr]
    activeAddr*: EndpointAddr
    heardFromPeer*: bool
    recvHandshake*: bool
    ackHandshake*: bool
    pingMs*: float
    lastHeard*: float
    connectionState: PeerConnectionState

  GameNet* = object ## Client networking state across matchmaking, hole punching, and gameplay.
    phase*: NetPhase
    rng: Rand

    # Matchmaking (TCP + UDP NAT probe)
    serverHost*: string
    serverAddr*: EndpointAddr
    probeAddr*: EndpointAddr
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
    leaderTerm: uint64
    peers*: Table[int, PeerStatus]
    lastPunchSent: float
    holePunchStartedAt: float

    # Lockstep tick synchronization
    sentLocalTick*: bool
    tickAccum*: float
    waitForInputsSince: float
    lastInputResend: float
    nextSyncSeq: uint64
    lastAppliedSyncSeq: uint64
    queuedInputs: TickInputs[ActionNames]
    tickInputs: Table[uint64, Table[int, TickInputs[ActionNames]]]
    localChecksums: Table[uint64, uint64]

proc sendToPeerCandidates(ps: PeerSocket, status: PeerStatus, msg: PeerMsg) =
  ## Sends `msg` to the nominated active endpoint if known, or to all ICE candidates.
  if status.heardFromPeer and status.activeAddr.isValid():
    ps.socket.sendUdpPacket(status.activeAddr, msg)
  else:
    for cand in status.candidates:
      ps.socket.sendUdpPacket(cand, msg)

proc observePeerAddress(
  status: var PeerStatus,
  peerId: int,
  sender: EndpointAddr,
  nowSec: float,
) =
  ## Records inbound traffic from `sender` and nominates it as the active endpoint for `peerId`.
  status.lastHeard = nowSec
  if status.connectionState != Responsive:
    status.connectionState = Responsive
    info "Peer traffic resumed", topics = "sync", peerId
  if not status.heardFromPeer or status.activeAddr != sender:
    info "Nominated peer endpoint", topics = "nat", peerId, endpoint = sender
    status.activeAddr = sender
  status.heardFromPeer = true
  if sender notin status.candidates:
    status.candidates.add(sender)

proc sendP2pProbe(net: var GameNet, nowSec: float) =
  net.lastProbeSent = nowSec
  net.peerSock.socket.sendUdpPacket(
    net.probeAddr,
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
    net.serverConn = connectTcpMatchmaker(net.serverAddr.host, net.serverAddr.port)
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
      server = net.serverAddr, err = e.msg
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
    serverAddr: EndpointAddr(host: resolvedIp, port: port),
    probeAddr: EndpointAddr(host: resolvedIp, port: actualProbePort),
    lobbySize: MinLobbySize,
    peerSock: peerSock,
  )
  info "Network initialized", topics = "mm", host, tcp = result.serverAddr,
    udpProbe = result.probeAddr, localUdpPort = result.peerSock.boundPort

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
    tcp = net.serverAddr, udpProbe = net.probeAddr,
    localUdpPort = net.peerSock.boundPort, lobbySize = net.lobbySize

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
    tcp = net.serverAddr

proc returnToIdle*(net: var GameNet) =
  ## Ends the current match and clears its state while keeping the UDP socket reusable.
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil
  net.phase = Idle
  net.probeConfirmed = false
  net.probeToken = 0
  net.readySent = false
  net.myId = 0
  net.leaderId = 0
  net.leaderOrder.setLen(0)
  net.peers.clear()
  net.sentLocalTick = false
  net.tickAccum = 0.0
  net.queuedInputs.setLen(0)
  net.tickInputs.clear()
  net.localChecksums.clear()
  net.nextSyncSeq = 0
  net.lastAppliedSyncSeq = 0

proc close*(net: var GameNet) =
  ## Closes both the P2P UDP socket and the matchmaker TCP connection if open.
  net.peerSock.close()
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil

func handshakedPeerCount*(net: GameNet): int =
  ## Returns the number of remote peers that have completed a two-way P2P handshake.
  for status in net.peers.values:
    if status.recvHandshake and status.ackHandshake:
      inc result

func allPeersHandshaked*(net: GameNet): bool =
  ## Returns true when all remote peers in the lobby have completed P2P handshakes.
  if net.peers.len == 0:
    return false
  for status in net.peers.values:
    if not (status.recvHandshake and status.ackHandshake):
      return false
  result = true

func averagePingMs*(net: GameNet): float =
  ## Returns the average round-trip handshake ping in milliseconds across all peers.
  if net.peers.len == 0:
    return 0.0
  var total = 0.0
  for status in net.peers.values:
    total += status.pingMs
  result = total / net.peers.len.float

proc broadcastToPeers*(net: GameNet, msg: PeerMsg) =
  ## Sends `msg` to the active endpoint of every peer in the match.
  for status in net.peers.values:
    net.peerSock.socket.sendUdpPacket(status.activeAddr, msg)

proc recordChecksum*(net: var GameNet, tick: uint64, checksum: uint64) =
  ## Records the local simulation checksum at `tick` for leader desync detection.
  ## Store the pre-step checksum under `sim.simTick` so `localChecksums[T]` always
  ## matches the checksum peers send in `PeerInput(lastTick: T)`.
  net.localChecksums[tick] = checksum

proc broadcastSyncState*(net: var GameNet, sim: GameSim) =
  ## Broadcasts an authoritative `SyncState` snapshot of `sim` to all peers.
  inc net.nextSyncSeq
  net.broadcastToPeers(SyncState(
    senderId: net.myId,
    syncSeq: net.nextSyncSeq,
    sim: sim,
    syncLeaderTerm: VarUInt64(net.leaderTerm),
  ))

func allInputsReadyForCurrentTick(net: GameNet, simTick: uint64): bool =
  if simTick notin net.tickInputs:
    return false
  let inputsForTick = net.tickInputs[simTick]
  if net.myId notin inputsForTick:
    return false
  # GameSim already leaves players with missing inputs in place.
  for peerId, status in net.peers.pairs:
    if status.connectionState == Responsive and peerId notin inputsForTick:
      return false
  result = true

proc updatePeerLiveness(net: var GameNet, nowSec: float) =
  for peerId, status in net.peers.mpairs:
    if status.connectionState == Responsive and nowSec - status.lastHeard >= PeerDisconnectTimeout:
      status.connectionState = Disconnected
      warn "Peer disconnected; missing inputs count as empty", topics = "sync", peerId

proc expireSilentPeers(net: var GameNet, nowSec: float): seq[int] =
  for peerId, status in net.peers.pairs:
    if nowSec - status.lastHeard >= PeerDisconnectTimeout + DisconnectGracePeriod:
      result.add(peerId)
  for peerId in result:
    net.peers.del(peerId)
    for inputsForTick in net.tickInputs.mvalues:
      inputsForTick.del(peerId)
    warn "Peer disconnect grace period expired; ignoring peer for the rest of the match",
      topics = "sync", peerId

proc setLeader(net: var GameNet, playerId: int, term: uint64) =
  let previousLeaderId = net.leaderId
  net.leaderId = playerId
  net.leaderTerm = term
  # Snapshot sequence numbers are scoped to a particular leader and term.
  net.nextSyncSeq = 0
  net.lastAppliedSyncSeq = 0
  info "Leader changed", topics = "sync", localPlayerId = net.myId,
    previousLeaderId, leaderId = playerId, leaderTerm = term

proc updateLeader(net: var GameNet) =
  if net.myId == net.leaderId or
      (net.leaderId in net.peers and net.peers[net.leaderId].connectionState == Responsive):
    return
  # Only the first responsive player in the shared order nominates itself locally.
  for playerId in net.leaderOrder:
    if playerId == net.myId:
      net.setLeader(playerId, net.leaderTerm + 1)
      break
    if playerId in net.peers and net.peers[playerId].connectionState == Responsive:
      break

proc handleLeaderAnnouncement(net: var GameNet, playerId: int, term: uint64) =
  let rank = net.leaderOrder.find(playerId)
  if rank < 0 or term < net.leaderTerm:
    return
  # Peers can nominate concurrently if they observe different outages.
  if term > net.leaderTerm or rank < net.leaderOrder.find(net.leaderId):
    net.setLeader(playerId, term)

proc broadcastLocalInput(
  net: GameNet, tick: uint64, checksum: uint64, inputs: TickInputs[ActionNames],
) =
  # Repeating the announcement on each input lets peers recover from UDP packet loss.
  let announcedTerm = if net.myId == net.leaderId: net.leaderTerm else: 0'u64
  net.broadcastToPeers(PeerInput(
    senderId: net.myId,
    lastTick: tick,
    inputs: inputs,
    stateChecksum: checksum,
    announcedLeaderTerm: VarUInt64(announcedTerm),
  ))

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
      info "Reconnecting to matchmaker", topics = "mm",
        server = fmt"{net.serverHost}:{net.serverAddr.port}"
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

    of MatchFound(yourId, peers):
      net.myId = yourId
      net.peers.clear()
      net.queuedInputs.setLen(0)
      net.tickInputs.clear()
      net.localChecksums.clear()
      net.nextSyncSeq = 0
      net.lastAppliedSyncSeq = 0
      # Note: `sim.simTick` is only reset on `MatchStarted`. If rematch / play-again
      # support is added later, reset `sim.simTick = 0` here too so `handlePeerPackets`
      # (`if lastTick >= activeTick`) doesn't drop early tick-0 inputs during `HolePunching`.
      for ep in peers:
        if ep.id != net.myId:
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
      if net.peers.len != net.lobbySize - 1:
        warn "Cannot start hole punching without the full peer roster", topics = "nat",
          peerCount = net.peers.len, lobbySize = net.lobbySize
        net.serverConn.close()
        return
      net.phase = HolePunching
      net.holePunchStartedAt = nowSec
      net.lastPunchSent = nowSec - HolePunchInterval
      info "Starting ICE-style P2P hole punching", topics = "nat",
        playerId = net.myId, localUdpPort = net.peerSock.boundPort

    of StartGame(startLeaderId, leaderOrder):
      net.leaderId = startLeaderId
      net.leaderOrder = leaderOrder
      net.leaderTerm = 0
      for status in net.peers.mvalues:
        status.lastHeard = nowSec
      net.queuedInputs.setLen(0)
      net.tickAccum = 0.0
      net.sentLocalTick = false
      net.phase = Playing
      let elapsed = nowSec - net.holePunchStartedAt
      info "Match started", topics = "mm", elapsed = fmt"{elapsed:.2f}s",
        playerId = net.myId, leaderId = net.leaderId, order = net.leaderOrder
      net.serverConn.close()
      net.serverConn = nil
      var playerIds = @[net.myId]
      for peerId in net.peers.keys:
        playerIds.add(peerId)
      events.add NetEvent(MatchStarted(playerIds: playerIds))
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
          net.probeAddr,
          NatProbeMsg(ProbeKeepAlive()),
        )

    if nowSec - net.lastKeepAliveSent >= KeepAliveInterval:
      net.lastKeepAliveSent = nowSec
      net.serverConn.sendMsg(KeepAlive())

proc pruneTicksBefore[V](t: var Table[uint64, V], minTick: uint64) =
  var stale: seq[uint64]
  for k in t.keys:
    if k < minTick:
      stale.add(k)
  for k in stale:
    t.del(k)

proc handlePeerPackets(
  net: var GameNet,
  activeTick: var uint64,
  activeChecksum: var uint64,
  nowSec: float,
  events: var seq[NetEvent],
  syncRequested: var bool,
) =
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
          net.peerSock.socket.sendUdpPacket(
            net.peers[sid].activeAddr,
            PeerMsg(Handshake(
              senderId: net.myId,
              ack: true,
              timestamp: timestamp,
            )),
          )
        else:
          net.peers[sid].ackHandshake = true
          net.peers[sid].pingMs = max(0.0, (nowSec - timestamp) * 1000.0)

    of PeerInput(lastTick, inputs, stateChecksum, announcedLeaderTerm):
      if sid in net.peers:
        if net.phase == Playing and uint64(announcedLeaderTerm) != 0:
          net.handleLeaderAnnouncement(sid, uint64(announcedLeaderTerm))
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
            syncRequested = true

    of SyncState(syncSeq, remoteSim, syncLeaderTerm):
      if net.phase == Playing and sid in net.peers and sid == net.leaderId and
          uint64(syncLeaderTerm) == net.leaderTerm and
          syncSeq > net.lastAppliedSyncSeq:
        var syncedSim = remoteSim
        # A snapshot can predate a peer's permanent removal from this match.
        for playerId in net.leaderOrder:
          if playerId != net.myId and playerId notin net.peers:
            syncedSim.killPlayer(playerId)
        let syncedChecksum = syncedSim.currentChecksum()
        warn "Applying SyncState from leader", topics = "sync",
          leaderId = sid, syncSeq, localTick = activeTick, syncedTick = syncedSim.simTick,
          localChecksum = fmt"0x{activeChecksum:016x}",
          syncedChecksum = fmt"0x{syncedChecksum:016x}"
        net.lastAppliedSyncSeq = syncSeq
        activeTick = syncedSim.simTick
        activeChecksum = syncedChecksum
        net.queuedInputs.setLen(0)
        net.tickInputs.pruneTicksBefore(activeTick)
        for perPlayer in net.tickInputs.mvalues:
          perPlayer.del(net.myId)
        net.localChecksums.clear()
        net.tickAccum = 0.0
        net.sentLocalTick = false
        events.add NetEvent(StateSynced(sim: syncedSim))

proc updateHolePunching(net: var GameNet, nowSec: float) =
  if nowSec - net.lastPunchSent >= HolePunchInterval:
    net.lastPunchSent = nowSec
    for status in net.peers.values:
      if not (status.recvHandshake and status.ackHandshake):
        for cand in status.candidates:
          net.peerSock.socket.sendUdpPacket(
            cand,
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
  net.updatePeerLiveness(nowSec)
  net.updateLeader()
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

    net.broadcastLocalInput(activeTick, activeChecksum, localInputs)

  if net.sentLocalTick:
    let allReady = net.allInputsReadyForCurrentTick(activeTick)
    if allReady or (nowSec - net.waitForInputsSince >= TickFallbackTimeout):
      if not allReady:
        var receivedFrom: seq[int]
        if activeTick in net.tickInputs:
          for id in net.tickInputs[activeTick].keys:
            receivedFrom.add(id)
        warn "Tick fallback timeout; stepping without all peer inputs", topics = "sync",
          tick = activeTick,
          receivedFrom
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
      net.broadcastLocalInput(activeTick, activeChecksum, resendInputs)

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
    syncRequested = false
  # Late packets cannot extend an already expired grace period.
  let expiredPeers = if net.phase == Playing: net.expireSilentPeers(nowSec) else: @[]
  net.handlePeerPackets(activeTick, activeChecksum, nowSec, result, syncRequested)
  for peerId in expiredPeers:
    result.add NetEvent(PeerExpired(peerId: peerId))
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
    if syncRequested and net.myId == net.leaderId:
      result.add NetEvent(SyncRequested())
