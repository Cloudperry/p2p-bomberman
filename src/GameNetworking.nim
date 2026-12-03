## Client-side networking session for TCP matchmaking, UDP NAT probing,
## ICE-style P2P hole punching, Bully leader election, and lockstep tick
## input synchronization.
##
## Emits `NetEvent`s rather than mutating `GameSim` directly so `GameClient`
## remains the single owner of simulation state and lifecycle.

import std/[hashes, monotimes, random, sequtils, strformat, strutils, tables]
import pkg/[chronicles, regex]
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
  PeerDisconnectTimeout* = 0.50
  DisconnectGracePeriod* = 10.0
  ElectionRetryInterval* = 0.08
  ElectionTimeout* = 0.25
  CoordinatorTimeout* = 0.50
  CoordinatorResendInterval* = 0.20

  MatchmakerServerPattern = re2"""(?x)
    \A
    \s*
    (?P<host>[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*)
    (?::(?P<port>[0-9]{1,5}))?
    \s*
    \z
  """

type
  NetPhase* = enum
    Idle
    Searching
    HolePunching
    Playing

  ElectionState* = enum
    Settled
    ElectionActive
    WaitingForLeader

  MatchmakerTarget* = object ## Configured matchmaker endpoint (shared TCP control + UDP NAT probe).
    host*: string
    endpoint*: EndpointAddr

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

  PeerStatus* = object ## Endpoint, handshake, and liveness state for a remote peer.
    candidates*: seq[EndpointAddr]
    activeAddr*: EndpointAddr
    heardFromPeer*: bool
    recvHandshake*: bool
    ackHandshake*: bool
    pingMs*: float
    lastHeard*: float
    isConnected*: bool

  GameNet* = object ## Client networking state across matchmaking, hole punching, and gameplay.
    phase*: NetPhase
    rng: Rand

    # Matchmaking (TCP + UDP NAT probe)
    servers*: seq[MatchmakerTarget]
    serverIdx*: int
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

    # P2P raw UDP & Bully leader election (PeerProtocol)
    peerSock*: PeerSocket
    myId*: int
    leaderId*: int
    leaderOrder*: seq[int]
    leaderTerm*: uint64
    electionState*: ElectionState
    electionDeadline: float
    lastElectionSend: float
    peers*: Table[int, PeerStatus]
    lastPunchSent: float
    holePunchStartedAt: float

    # Lockstep tick synchronization
    dropHalfOutboundInputs*: bool
    sentLocalTick*: bool
    tickAccum*: float
    waitForInputsSince: float
    lastInputResend: float
    nextSyncSeq: uint64
    lastAppliedSyncSeq: uint64
    queuedInputs: TickInputs[ActionNames]
    sentOutboundInputs: TickInputs[ActionNames]
    tickInputs: Table[uint64, Table[int, TickInputs[ActionNames]]]
    localChecksums: Table[uint64, Hash]

proc initMatchmakerTarget*(host: string, port: int): MatchmakerTarget =
  ## Resolves `host` and builds a `MatchmakerTarget`.
  MatchmakerTarget(
    host: host,
    endpoint: EndpointAddr(host: resolveIpv4(host), port: port),
  )

proc parseMatchmakerTarget*(
  spec: string,
  defaultPort = 1999,
): MatchmakerTarget =
  ## Parses `"host"` or `"host:port"` into a `MatchmakerTarget`.
  var m: RegexMatch2
  if not spec.match(MatchmakerServerPattern, m):
    raise newException(ValueError, "Invalid matchmaker server entry: " & spec)
  let
    host = spec[m.group("host")]
    portSlice = m.group("port")
    port =
      if portSlice != reNonCapture:
        parseInt(spec[portSlice])
      else:
        defaultPort
  if port notin 1 .. 65535:
    raise newException(ValueError, "Invalid matchmaker port in server entry: " & spec)
  initMatchmakerTarget(host, port)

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
  if not status.isConnected:
    status.isConnected = true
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
    net.servers[net.serverIdx].endpoint,
    NatProbeMsg(ProbeRegister(token: net.probeToken)),
  )

proc connectAndQueue*(net: var GameNet, nowSec: float) =
  ## Connects (or reconnects) the TCP control channel to the next reachable
  ## matchmaker in `net.servers` and registers a UDP probe.
  net.lastConnectAttempt = nowSec
  net.lastKeepAliveSent = nowSec
  net.lastP2pKeepAlive = nowSec
  net.probeToken = net.rng.rand(1'u64 .. uint64.high)
  net.probeConfirmed = false
  if net.serverConn != nil:
    net.serverConn.close()
    net.serverConn = nil

  for _ in 0 ..< net.servers.len:
    let target = net.servers[net.serverIdx]
    try:
      net.serverConn = connectTcpMatchmaker(target.endpoint.host, target.endpoint.port)
      let localHost = net.serverConn.localHostIp()
      net.serverConn.sendMsg(FindGame(
        lobbySize: net.lobbySize.uint8,
        localHost: localHost,
        localPort: net.peerSock.boundPort,
        probeToken: net.probeToken,
      ))
      net.sendP2pProbe(nowSec)
      info "Queued at matchmaker", topics = "mm", serverIdx = net.serverIdx,
        host = target.host, endpoint = target.endpoint,
        localUdpPort = net.peerSock.boundPort, lobbySize = net.lobbySize
      return
    except CatchableError as e:
      warn "TCP connect to matchmaker failed", topics = "mm", serverIdx = net.serverIdx,
        server = target.endpoint, err = e.msg
      net.serverConn = nil
      net.serverIdx = (net.serverIdx + 1) mod net.servers.len

proc initGameNet*(
  servers: openArray[MatchmakerTarget],
  p2pPort = 0,
): GameNet =
  ## Initializes the P2P UDP socket and matchmaker server list in the `Idle` phase.
  doAssert servers.len > 0, "At least one matchmaker server is required"
  let
    peerSock = initPeerSocket(port = p2pPort)
    seed = getMonoTime().ticks xor int64(peerSock.boundPort)
  result = GameNet(
    phase: Idle,
    rng: initRand(seed),
    servers: @servers,
    serverIdx: 0,
    lobbySize: MinLobbySize,
    peerSock: peerSock,
  )
  info "Network initialized", topics = "mm",
    servers = result.servers.mapIt(fmt"{it.host}:{it.endpoint.port}").join(", "),
    localUdpPort = result.peerSock.boundPort

proc initGameNet*(
  host: string,
  port: int,
  p2pPort = 0,
): GameNet =
  ## Convenience overload initializing `GameNet` with a single matchmaker server.
  initGameNet([initMatchmakerTarget(host, port)], p2pPort)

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
  net.serverIdx = 0
  net.peers.clear()
  net.connectAndQueue(nowSec)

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
  let target = net.servers[net.serverIdx]
  info "Left matchmaking queue", topics = "mm", serverIdx = net.serverIdx,
    host = target.host, endpoint = target.endpoint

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
  net.leaderTerm = 0
  net.electionState = Settled
  net.electionDeadline = 0.0
  net.lastElectionSend = 0.0
  net.peers.clear()
  net.sentLocalTick = false
  net.tickAccum = 0.0
  net.queuedInputs.setLen(0)
  net.sentOutboundInputs.setLen(0)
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

proc recordChecksum*(net: var GameNet, tick: uint64, checksum: Hash) =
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
    syncLeaderTerm: net.leaderTerm,
  ))

func allInputsReadyForCurrentTick(net: GameNet, simTick: uint64): bool =
  if simTick notin net.tickInputs:
    return false
  let inputsForTick = net.tickInputs[simTick]
  if net.myId notin inputsForTick:
    return false
  # GameSim already leaves players with missing inputs in place.
  for peerId, status in net.peers.pairs:
    if status.isConnected and peerId notin inputsForTick:
      return false
  result = true

proc updatePeerLiveness(net: var GameNet, nowSec: float) =
  for peerId, status in net.peers.mpairs:
    if status.isConnected and nowSec - status.lastHeard >= PeerDisconnectTimeout:
      status.isConnected = false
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

func outranks(net: GameNet, a, b: int): bool =
  let
    ra = net.leaderOrder.find(a)
    rb = net.leaderOrder.find(b)
  ra >= 0 and (rb < 0 or ra < rb)

proc setLeader(net: var GameNet, leaderId: int, term: uint64) =
  net.leaderId = leaderId
  net.leaderTerm = term
  net.electionState = Settled
  # Snapshot sequence numbers are scoped to a particular leader and term.
  net.nextSyncSeq = 0
  net.lastAppliedSyncSeq = 0

proc sendCoordinator(net: GameNet, dest: EndpointAddr, activeTick: uint64) =
  net.peerSock.socket.sendUdpPacket(
    dest,
    PeerMsg(Coordinator(
      senderId: net.myId,
      coordTerm: net.leaderTerm,
      coordTick: activeTick,
    )),
  )

proc sendElectionToHigherPeers(net: var GameNet, nowSec: float) =
  net.lastElectionSend = nowSec
  for peerId, status in net.peers.pairs:
    if net.outranks(peerId, net.myId):
      net.peerSock.socket.sendUdpPacket(
        status.activeAddr,
        PeerMsg(Election(senderId: net.myId)),
      )

proc becomeCoordinator(net: var GameNet, activeTick: uint64, nowSec: float) =
  net.setLeader(net.myId, net.leaderTerm + 1)
  net.lastElectionSend = nowSec
  net.broadcastToPeers(PeerMsg(Coordinator(
    senderId: net.myId,
    coordTerm: net.leaderTerm,
    coordTick: activeTick,
  )))
  info "Became leader, broadcasting COORDINATOR", topics = "elections",
    localId = net.myId, term = net.leaderTerm

proc startElection(net: var GameNet, activeTick: uint64, nowSec: float): bool =
  var hasHigherPeer = false
  for peerId in net.peers.keys:
    if net.outranks(peerId, net.myId):
      hasHigherPeer = true
      break
  if not hasHigherPeer:
    net.becomeCoordinator(activeTick, nowSec)
    return false
  net.electionState = ElectionActive
  net.electionDeadline = nowSec + ElectionTimeout
  net.sendElectionToHigherPeers(nowSec)
  result = true

proc updateElection(net: var GameNet, activeTick: uint64, nowSec: float) =
  case net.electionState
  of Settled:
    if net.myId == net.leaderId:
      if nowSec - net.lastElectionSend >= CoordinatorResendInterval:
        net.lastElectionSend = nowSec
        net.broadcastToPeers(PeerMsg(Coordinator(
          senderId: net.myId,
          coordTerm: net.leaderTerm,
          coordTick: activeTick,
        )))
    elif net.leaderId notin net.peers or not net.peers[net.leaderId].isConnected:
      let prevLeaderId = net.leaderId
      if net.startElection(activeTick, nowSec):
        warn "Leader disconnected, broadcasting ELECTION", topics = "elections",
          localId = net.myId, leaderId = prevLeaderId
  of ElectionActive:
    if nowSec >= net.electionDeadline:
      net.becomeCoordinator(activeTick, nowSec)
    elif nowSec - net.lastElectionSend >= ElectionRetryInterval:
      net.sendElectionToHigherPeers(nowSec)
  of WaitingForLeader:
    if nowSec >= net.electionDeadline:
      if net.startElection(activeTick, nowSec):
        warn "Timed out waiting for COORDINATOR, broadcasting ELECTION",
          topics = "elections", localId = net.myId

proc updateMatchmaking(
  net: var GameNet,
  nowSec: float,
  events: var seq[NetEvent],
) =
  if net.serverConn == nil or net.serverConn.closed:
    if net.serverConn != nil and net.serverConn.closed:
      warn "Lost TCP connection to matchmaker; retrying", topics = "mm",
        phase = net.phase, serverIdx = net.serverIdx
      net.serverConn = nil
      net.probeConfirmed = false
      if net.phase == HolePunching:
        net.phase = Searching
        net.readySent = false
        net.peers.clear()
      if net.servers.len > 1:
        net.serverIdx = (net.serverIdx + 1) mod net.servers.len
        if net.phase == Searching:
          net.connectAndQueue(nowSec)
        return
    if net.phase == Searching and nowSec - net.lastConnectAttempt >= ReconnectInterval:
      let target = net.servers[net.serverIdx]
      info "Reconnecting to matchmaker", topics = "mm",
        serverIdx = net.serverIdx, server = fmt"{target.host}:{target.endpoint.port}"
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
      net.sentOutboundInputs.setLen(0)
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
            isConnected: true,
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
      net.leaderOrder = leaderOrder
      net.setLeader(startLeaderId, term = 1'u64)
      net.lastElectionSend = nowSec
      for status in net.peers.mvalues:
        status.lastHeard = nowSec
        status.isConnected = true
      net.queuedInputs.setLen(0)
      net.sentOutboundInputs.setLen(0)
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
          net.servers[net.serverIdx].endpoint,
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
  activeChecksum: var Hash,
  nowSec: float,
  events: var seq[NetEvent],
  syncRequested: var bool,
) =
  for pkt in net.peerSock.pollPeerPackets():
    let sid = pkt.msg.senderId
    if sid in net.peers:
      let wasDisconnected = not net.peers[sid].isConnected
      net.peers[sid].observePeerAddress(sid, pkt.sender, nowSec)
      if wasDisconnected and net.phase == Playing and
          net.myId == net.leaderId and net.electionState == Settled:
        net.sendCoordinator(net.peers[sid].activeAddr, activeTick)
        syncRequested = true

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

    of PeerInput(lastTick, inputs, stateChecksum):
      if sid in net.peers:
        if lastTick >= activeTick:
          if lastTick notin net.tickInputs:
            net.tickInputs[lastTick] = default(Table[int, TickInputs[ActionNames]])
          net.tickInputs[lastTick][sid] = inputs

        if net.myId == net.leaderId and net.electionState == Settled:
          if activeTick > 1 and lastTick < activeTick - 1:
            warn "Peer fell behind leader; broadcasting SyncState", topics = "sync",
              peerId = sid, peerTick = lastTick, leaderTick = activeTick
            syncRequested = true
          elif lastTick in net.localChecksums:
            let localChecksum = net.localChecksums[lastTick]
            if stateChecksum != localChecksum:
              warn "Checksum mismatch detected; broadcasting SyncState", topics = "sync",
                peerId = sid, tick = lastTick, leaderTick = activeTick,
                peerChecksum = "0x" & stateChecksum.toHex(),
                localChecksum = "0x" & localChecksum.toHex()
              syncRequested = true

    of SyncState(syncSeq, remoteSim, syncLeaderTerm):
      if net.phase == Playing and sid in net.peers and sid == net.leaderId and
          net.electionState == Settled and syncLeaderTerm == net.leaderTerm and
          syncSeq > net.lastAppliedSyncSeq:
        var syncedSim = remoteSim
        # A snapshot can predate a peer's permanent removal from this match.
        for playerId in net.leaderOrder:
          if playerId != net.myId and playerId notin net.peers:
            syncedSim.killPlayer(playerId)
        let syncedChecksum = hash(syncedSim)
        warn "Applying SyncState from leader", topics = "sync",
          leaderId = sid, syncSeq, localTick = activeTick, syncedTick = syncedSim.simTick,
          localChecksum = "0x" & activeChecksum.toHex(),
          syncedChecksum = "0x" & syncedChecksum.toHex()
        net.lastAppliedSyncSeq = syncSeq
        activeTick = syncedSim.simTick
        activeChecksum = syncedChecksum
        net.queuedInputs.setLen(0)
        net.sentOutboundInputs.setLen(0)
        net.tickInputs.pruneTicksBefore(activeTick)
        for perPlayer in net.tickInputs.mvalues:
          perPlayer.del(net.myId)
        net.localChecksums.clear()
        net.tickAccum = 0.0
        net.sentLocalTick = false
        events.add NetEvent(StateSynced(sim: syncedSim))
        if net.outranks(net.myId, sid):
          info "Synced with lower leader, preempting", topics = "elections",
            localId = net.myId, fromPeer = sid, term = net.leaderTerm
          discard net.startElection(activeTick, nowSec)

    of Election:
      if net.phase == Playing and sid in net.peers and net.outranks(net.myId, sid):
        net.peerSock.socket.sendUdpPacket(
          net.peers[sid].activeAddr,
          PeerMsg(ElectionOk(senderId: net.myId)),
        )
        info "Received ELECTION, sent OK", topics = "elections",
          localId = net.myId, fromPeer = sid
        if net.electionState == Settled and net.myId == net.leaderId:
          net.sendCoordinator(net.peers[sid].activeAddr, activeTick)
        elif net.electionState == Settled:
          discard net.startElection(activeTick, nowSec)

    of ElectionOk:
      if net.phase == Playing and sid in net.peers and
          net.electionState == ElectionActive and net.outranks(sid, net.myId):
        net.electionState = WaitingForLeader
        net.electionDeadline = nowSec + CoordinatorTimeout
        info "Received OK from other peer, waiting for leader to send COORDINATOR",
          topics = "elections", localId = net.myId, fromPeer = sid

    of Coordinator(coordTerm, coordTick):
      if net.phase == Playing and sid in net.peers:
        if net.outranks(net.myId, sid):
          if activeTick < coordTick:
            if coordTerm > net.leaderTerm or
                (coordTerm == net.leaderTerm and (net.leaderId != sid or net.electionState != Settled)):
              net.setLeader(sid, coordTerm)
              info "Accepted lower COORDINATOR to sync before preempting",
                topics = "elections", localId = net.myId, leaderId = sid, term = coordTerm,
                localTick = activeTick, coordTick
          elif coordTerm >= net.leaderTerm and net.electionState != ElectionActive:
            net.leaderTerm = coordTerm
            info "Preempting lower leader", topics = "elections",
              localId = net.myId, fromPeer = sid, term = coordTerm
            discard net.startElection(activeTick, nowSec)
        elif coordTerm > net.leaderTerm or
            (coordTerm == net.leaderTerm and (net.leaderId != sid or net.electionState != Settled)):
          net.setLeader(sid, coordTerm)
          info "Received COORDINATOR, became follower", topics = "elections",
            localId = net.myId, leaderId = sid, term = coordTerm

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

proc filterOutboundInputs(
  net: var GameNet,
  localInputs: TickInputs[ActionNames],
): TickInputs[ActionNames] =
  ## When `dropHalfOutboundInputs` is enabled, drops each outbound action with 50% probability.
  if not net.dropHalfOutboundInputs:
    return localInputs
  for action in localInputs:
    if net.rng.rand(1) == 0:
      result.add(action)

proc updatePlaying(
  net: var GameNet,
  activeTick: uint64,
  activeChecksum: Hash,
  frameInputs: TickInputs[ActionNames],
  dt: float,
  nowSec: float,
  events: var seq[NetEvent],
) =
  net.updatePeerLiveness(nowSec)
  net.updateElection(activeTick, nowSec)
  for action in frameInputs:
    net.queuedInputs.addOrReplace(action)

  net.tickAccum += dt
  if not net.sentLocalTick and net.tickAccum >= TickInterval:
    net.tickAccum -= TickInterval
    let
      localInputs = move net.queuedInputs
      outboundInputs = net.filterOutboundInputs(localInputs)
    net.queuedInputs.setLen(0)

    if outboundInputs.len < localInputs.len:
      warn "Debug: dropped outbound inputs", topics = "sync",
        tick = activeTick, localCount = localInputs.len, sentCount = outboundInputs.len

    if activeTick notin net.tickInputs:
      net.tickInputs[activeTick] = default(Table[int, TickInputs[ActionNames]])
    net.tickInputs[activeTick][net.myId] = localInputs
    net.sentOutboundInputs = outboundInputs
    net.sentLocalTick = true
    net.waitForInputsSince = nowSec
    net.lastInputResend = nowSec

    net.broadcastToPeers(PeerInput(
      senderId: net.myId,
      lastTick: activeTick,
      inputs: net.sentOutboundInputs,
      stateChecksum: activeChecksum,
    ))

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
      net.sentOutboundInputs.setLen(0)
      net.sentLocalTick = false
      events.add NetEvent(TickReady(inputs: inputsForTick))
    elif nowSec - net.lastInputResend >= InputResendInterval:
      net.lastInputResend = nowSec
      net.broadcastToPeers(PeerInput(
        senderId: net.myId,
        lastTick: activeTick,
        inputs: net.sentOutboundInputs,
        stateChecksum: activeChecksum,
      ))

proc updateNetwork*(
  net: var GameNet,
  simTick: uint64,
  simChecksum: Hash,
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
    if syncRequested and net.myId == net.leaderId and net.electionState == Settled:
      result.add NetEvent(SyncRequested())
