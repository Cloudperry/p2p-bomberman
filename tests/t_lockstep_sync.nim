## Integration tests for multi-peer P2P UDP lockstep synchronization, sub-tick
## input batching, packet-loss resend / fallback timeout, Bully leader election,
## and leader `SyncState` desync recovery.

import std/[hashes, options, os, tables]
import pkg/[unittest2, vmath]
import GameNetworking, GameSimulation, Input, PeerProtocol

const TestHistorySize = 64

type
  TestPeer = object
    net: GameNet
    sim: GameSim
    history: ReplayBuffer[TestHistorySize, ActionNames]

func moveAction(action: ActionNames): StoredAction[ActionNames] =
  StoredAction[ActionNames](name: action, args: BoolInput(boolVal: true))

proc initPeerMesh(
  peerCount: int,
  nowSec: float,
  leaderOrder: seq[int] = @[],
): seq[TestPeer] =
  ## Creates `peerCount` P2P peers bound to ephemeral localhost UDP ports in `Playing` phase.
  var playerIds: seq[int]
  for id in 0 ..< peerCount:
    playerIds.add(id)
    result.add(TestPeer(net: initGameNet("127.0.0.1", port = 0)))

  let order = if leaderOrder.len > 0: leaderOrder else: playerIds
  for id in 0 ..< peerCount:
    result[id].net.myId = id
    result[id].net.leaderId = order[0]
    result[id].net.leaderOrder = order
    result[id].net.leaderTerm = 1
    result[id].net.phase = Playing
    for otherId in 0 ..< peerCount:
      if otherId != id:
        result[id].net.peers[otherId] = PeerStatus(
          activeAddr: EndpointAddr(
            host: "127.0.0.1",
            port: result[otherId].net.peerSock.boundPort,
          ),
          heardFromPeer: true,
          recvHandshake: true,
          ackHandshake: true,
          lastHeard: nowSec,
          isConnected: true,
        )
    result[id].sim.initSimulation(playerIds)
    result[id].net.recordChecksum(
      result[id].sim.simTick,
      hash(result[id].sim),
    )

proc closeAll(peers: var openArray[TestPeer]) =
  for peer in peers.mitems:
    peer.net.close()

proc stepPeer(
  peer: var TestPeer,
  dt: float,
  nowSec: float,
  pendingInputs: TickInputs[ActionNames] = @[],
): seq[NetEvent] =
  ## Mirrors `GameClient.update`'s `NetEvent` loop for headless integration testing.
  var frameData = FrameData(pendingInputs: pendingInputs)
  result = peer.net.updateNetwork(
    peer.sim.simTick,
    hash(peer.sim),
    frameData.pendingInputs,
    dt,
    nowSec = nowSec,
  )
  for event in result:
    case event
    of MatchStarted(playerIds):
      peer.history.clear()
      peer.sim.initSimulation(playerIds)
      peer.net.recordChecksum(peer.sim.simTick, hash(peer.sim))
    of PeerExpired(peerId):
      peer.sim.killPlayer(peerId)
      peer.net.recordChecksum(peer.sim.simTick, hash(peer.sim))
    of StateSynced(syncedSim):
      peer.sim = syncedSim
      peer.net.recordChecksum(peer.sim.simTick, hash(peer.sim))
    of SyncRequested:
      peer.net.broadcastSyncState(peer.sim)
    of TickReady(inputsForTick):
      peer.history.push(inputsForTick.getOrDefault(peer.net.myId))
      peer.sim.stepTick(frameData, inputsForTick)
      peer.net.recordChecksum(peer.sim.simTick, hash(peer.sim))

proc pumpLockstepTick(peers: var openArray[TestPeer], nowSec: var float) =
  ## Advances one full lockstep tick across all `peers` and delivers loopback UDP packets.
  nowSec += TickInterval
  for peer in peers.mitems:
    discard peer.stepPeer(TickInterval, nowSec)
  sleep(2)
  for peer in peers.mitems:
    discard peer.stepPeer(0.0, nowSec)

suite "P2P lockstep synchronization and desync recovery":
  test "3-peer lockstep batches sub-tick frame inputs and converges":
    var
      now = 10.0
      peers = initPeerMesh(peerCount = 3, nowSec = now)
    defer:
      peers.closeAll()

    # Simulate 4 render frames (20ms each = 80ms `TickInterval`).
    # Inputs are pressed on early sub-tick frames and followed by idle render frames.
    let subFrameDt = TickInterval / 4.0
    for frame in 0 ..< 4:
      now += subFrameDt
      let
        p0In = if frame == 0: @[moveAction(MoveRight)] else: @[]
        p1In = if frame == 1: @[moveAction(MoveLeft)] else: @[]
        p2In = if frame == 2: @[moveAction(MoveUp)] else: @[]
      discard peers[0].stepPeer(subFrameDt, now, p0In)
      discard peers[1].stepPeer(subFrameDt, now, p1In)
      discard peers[2].stepPeer(subFrameDt, now, p2In)

    sleep(2)
    for peer in peers.mitems:
      discard peer.stepPeer(0.0, now)

    check:
      peers[0].sim.simTick == 1
      peers[1].sim == peers[0].sim
      peers[2].sim == peers[0].sim
      hash(peers[1].sim) == hash(peers[0].sim)
      hash(peers[2].sim) == hash(peers[0].sim)
      peers[0].sim.players[0].gridPos == ivec2(2, 1)
      peers[0].sim.players[1].gridPos == ivec2(10, 9)
      peers[0].sim.players[2].gridPos == ivec2(11, 1) # blocked by top border wall
      peers[0].history.lastWritten == @[moveAction(MoveRight)]
      peers[1].history.lastWritten == @[moveAction(MoveLeft)]

  test "leader detects follower desync and heals state via SyncState":
    var
      now = 20.0
      peers = initPeerMesh(peerCount = 3, nowSec = now)
    defer:
      peers.closeAll()

    peers.pumpLockstepTick(now)
    peers.pumpLockstepTick(now)
    check peers[0].sim.simTick == 2

    # Corrupt follower 1 right before the next lockstep tick so leader and followers
    # step 2 -> 3 simultaneously while follower 1 reports a bad tick-2 checksum.
    peers[1].sim.players[1].gridPos = ivec2(5, 5)

    now += TickInterval
    discard peers[0].stepPeer(TickInterval, now, @[moveAction(MoveDown)])
    discard peers[1].stepPeer(TickInterval, now)
    discard peers[2].stepPeer(TickInterval, now)

    sleep(2)
    # Leader receives follower 1's mismatched checksum, steps 2 -> 3, and broadcasts `SyncState`.
    for peer in peers.mitems:
      discard peer.stepPeer(0.0, now)
    sleep(2)
    # Follower 1 receives and applies `SyncState` from the leader.
    for peer in peers.mitems:
      discard peer.stepPeer(0.0, now)

    check:
      peers[0].sim.simTick == 3
      peers[1].sim == peers[0].sim
      peers[2].sim == peers[0].sim
      hash(peers[1].sim) == hash(peers[0].sim)

    # Also verify rollback when a follower's `simTick` runs ahead of the leader.
    peers[1].sim.simTick = 6
    peers[1].sim.players[0].gridPos = ivec2(9, 9)
    peers[0].net.broadcastSyncState(peers[0].sim)
    sleep(2)
    discard peers[1].stepPeer(0.0, now)

    check:
      peers[1].sim.simTick == 3
      peers[1].sim == peers[0].sim

    # Subsequent lockstep ticks continue cleanly without re-desyncing.
    peers.pumpLockstepTick(now)
    check:
      peers[0].sim.simTick == 4
      peers[1].sim == peers[0].sim
      peers[2].sim == peers[0].sim

  test "dropped PeerInput recovers via resend and sustained silence stops blocking ticks":
    var
      now = 30.0
      peers = initPeerMesh(peerCount = 2, nowSec = now)
    defer:
      peers.closeAll()

    # Peer 0 reaches `TickInterval` slightly ahead of peer 1, and peer 0's initial
    # UDP `PeerInput(0)` packet is lost in transit. (Once `PeerInput` carries N ticks
    # of history from `ReplayBuffer`, also test asymmetric loss after a peer steps.)
    now += TickInterval
    discard peers[0].stepPeer(TickInterval, now, @[moveAction(MoveRight)])
    discard peers[1].stepPeer(TickInterval * 0.5, now, @[moveAction(MoveLeft)])
    sleep(1)
    discard peers[1].net.peerSock.pollPeerPackets() # drop peer 0's initial UDP packet

    # Advance by `InputResendInterval` (50ms << 500ms fallback timeout):
    # peer 0 resends `PeerInput(0)`, peer 1 finishes its tick, and both converge.
    now += InputResendInterval
    discard peers[0].stepPeer(0.0, now)
    sleep(1)
    discard peers[1].stepPeer(TickInterval * 0.5, now)
    sleep(2)
    discard peers[0].stepPeer(0.0, now)

    check:
      peers[0].sim.simTick == 1
      peers[1].sim == peers[0].sim
      peers[0].sim.players[0].gridPos == ivec2(2, 1)
      peers[0].sim.players[1].gridPos == ivec2(10, 9)

    # Peer 1 goes silent. Peer 0 first waits for its input, then steps without it.
    now += TickInterval
    discard peers[0].stepPeer(TickInterval, now, @[moveAction(MoveRight)])
    now += TickFallbackTimeout * 0.5
    discard peers[0].stepPeer(0.0, now)
    check peers[0].sim.simTick == 1

    now += TickFallbackTimeout
    discard peers[0].stepPeer(0.0, now)
    check:
      peers[0].sim.simTick == 2
      peers[0].sim.players[0].gridPos == ivec2(3, 1)
      peers[0].sim.players[1].isAlive
      peers[0].sim.winnerId().isNone

  test "a peer can resume during grace and forfeits once grace expires":
    var
      now = 40.0
      peers = initPeerMesh(peerCount = 2, nowSec = now)
    defer:
      peers.closeAll()

    now += 0.6
    discard peers[0].stepPeer(0.0, now)
    check peers[0].sim.players[1].isAlive

    now += 9.8
    discard peers[1].stepPeer(TickInterval, now, @[moveAction(MoveLeft)])
    discard peers[0].stepPeer(TickInterval, now)
    check:
      peers[0].sim.players[1].isAlive
      peers[0].sim.players[1].gridPos == ivec2(10, 9)

    # The resumed traffic must reset the deadline.
    now += 0.6
    discard peers[0].stepPeer(0.0, now)
    check peers[0].sim.players[1].isAlive

    # Even a packet waiting in the socket can't rejoin after the new deadline.
    now += 10.0
    peers[1].net.peerSock.socket.sendUdpPacket(peers[1].net.peers[0].activeAddr, PeerInput(
      senderId: 1,
      lastTick: peers[0].sim.simTick,
      inputs: @[moveAction(DropBomb)],
    ))
    discard peers[0].stepPeer(0.0, now)
    check:
      1 notin peers[0].net.peers
      not peers[0].sim.players[1].isAlive
      peers[0].sim.winnerId() == some(0)

  test "leader snapshots cannot revive an expired peer":
    var
      now = 60.0
      peers = initPeerMesh(peerCount = 3, nowSec = now)
    defer:
      peers.closeAll()

    now += 10.0
    peers[0].net.broadcastSyncState(peers[0].sim)
    discard peers[1].stepPeer(0.0, now)
    check peers[1].sim.players[2].isAlive

    now += 0.6
    peers[0].sim.players[0].gridPos = ivec2(2, 1)
    peers[0].net.broadcastSyncState(peers[0].sim)
    discard peers[1].stepPeer(0.0, now)
    check:
      2 notin peers[1].net.peers
      not peers[1].sim.players[2].isAlive
      peers[1].sim.players[0].gridPos == ivec2(2, 1)
      peers[1].sim.winnerId().isNone

    peers[0].sim.players[0].gridPos = ivec2(3, 1)
    peers[0].net.broadcastSyncState(peers[0].sim)
    discard peers[1].stepPeer(0.0, now + 0.1)
    check:
      not peers[1].sim.players[2].isAlive
      peers[1].sim.players[0].gridPos == ivec2(3, 1)

  test "Bully election promotes highest surviving peer with UDP loss tolerance and preemption":
    var
      now = 80.0
      peers = initPeerMesh(peerCount = 4, nowSec = now, leaderOrder = @[2, 1, 3, 0])
    defer:
      peers.closeAll()

    # Initial leader P2 stops responding. Lowest peer P0 notices first and sends ELECTION.
    now += PeerDisconnectTimeout + 0.01
    discard peers[0].stepPeer(0.0, now)
    check peers[0].net.electionState == ElectionActive

    # Drop P0's first ELECTION to P1 to test UDP loss recovery via retry.
    sleep(2)
    discard peers[1].net.peerSock.pollPeerPackets()
    discard peers[3].stepPeer(0.0, now) # P3 receives ELECTION, replies OK and starts ELECTION
    check peers[3].net.electionState == ElectionActive

    # P0 receives OK from P3 -> WaitingCoord. Retry fires and P1 receives ELECTION -> replies OK.
    now += ElectionRetryInterval + 0.01
    sleep(2)
    discard peers[0].stepPeer(0.0, now)
    discard peers[3].stepPeer(0.0, now)
    sleep(2)
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[3].stepPeer(0.0, now)

    check:
      peers[0].net.electionState == WaitingForLeader
      peers[3].net.electionState == WaitingForLeader
      peers[1].net.electionState == ElectionActive

    # After ElectionTimeout, P1 wins term 2 and sends COORDINATOR; drop P0's initial copy
    # and verify CoordinatorResendInterval heals P0.
    now += ElectionTimeout + 0.01
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[0].net.peerSock.pollPeerPackets() # drop initial COORDINATOR to P0
    discard peers[3].stepPeer(0.0, now)

    check:
      peers[1].net.leaderId == 1
      peers[3].net.leaderId == 1
      peers[1].net.leaderTerm == 2
      peers[3].net.leaderTerm == 2

    now += CoordinatorResendInterval + 0.01
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[0].stepPeer(0.0, now)
    check:
      peers[0].net.leaderId == 1
      peers[0].net.leaderTerm == 2
      peers[0].net.electionState == ElectionState.Settled

    # Stale SyncState from deposed leader P2 (term 1) is ignored.
    var bogusSim = peers[2].sim
    bogusSim.players[1].gridPos = ivec2(9, 9)
    peers[2].net.broadcastToPeers(SyncState(
      senderId: 2,
      syncSeq: 99,
      sim: bogusSim,
      syncLeaderTerm: 1,
    ))
    sleep(2)
    discard peers[3].stepPeer(0.0, now)
    check peers[3].sim.players[1].gridPos != ivec2(9, 9)

    # P2 recovers, hears P1's periodic COORDINATOR, and bullies/preempts to term 3.
    now += CoordinatorResendInterval + 0.01
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[2].stepPeer(0.0, now)
    sleep(2)
    discard peers[1].stepPeer(0.0, now)
    discard peers[3].stepPeer(0.0, now)
    discard peers[0].stepPeer(0.0, now)

    check:
      peers[2].net.leaderId == 2
      peers[1].net.leaderId == 2
      peers[3].net.leaderId == 2
      peers[0].net.leaderId == 2
      peers[2].net.leaderTerm == 3
      peers[1].net.leaderTerm == 3
      peers[3].net.leaderTerm == 3
      peers[0].net.leaderTerm == 3

  test "returning lagging leader syncs before preempting without rewinding the game":
    var
      now = 100.0
      peers = initPeerMesh(peerCount = 3, nowSec = now, leaderOrder = @[0, 1, 2])
    defer:
      peers.closeAll()

    # P0 stops responding while P1 and P2 elect P1 (term 2) and advance several ticks.
    now += PeerDisconnectTimeout + 0.01
    discard peers[1].stepPeer(0.0, now)
    discard peers[2].stepPeer(0.0, now)
    now += ElectionTimeout + 0.01
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[2].stepPeer(0.0, now)

    check:
      peers[1].net.leaderId == 1
      peers[2].net.leaderId == 1
      peers[1].net.leaderTerm == 2
      peers[2].net.leaderTerm == 2

    # Advance P1 and P2 by 3 ticks with player 1 moving while P0 stays frozen at tick 0.
    for _ in 0 ..< 3:
      now += TickInterval
      discard peers[1].stepPeer(TickInterval, now, @[moveAction(MoveLeft)])
      discard peers[2].stepPeer(TickInterval, now)
      sleep(2)
      discard peers[1].stepPeer(0.0, now)
      discard peers[2].stepPeer(0.0, now)
    # Drain packets that arrived on P0's socket while P0 was offline.
    discard peers[0].net.peerSock.pollPeerPackets()

    let expectedSim = peers[1].sim
    check:
      expectedSim.simTick == 3
      peers[2].sim == expectedSim
      peers[0].sim.simTick == 0

    # P0 returns and hears P1's periodic COORDINATOR (coordTick = 3).
    # P0 must accept P1 temporarily so it can sync instead of rewinding the match to tick 0.
    now += CoordinatorResendInterval + 0.01
    discard peers[1].stepPeer(0.0, now)
    sleep(2)
    discard peers[0].stepPeer(0.0, now)

    check:
      peers[0].net.leaderId == 1
      peers[0].net.leaderTerm == 2
      peers[0].sim.simTick == 0

    # P0 sends its next PeerInput -> P1 detects P0 resumed/fell behind and sends SyncState.
    now += TickInterval
    discard peers[0].stepPeer(TickInterval, now)
    sleep(2)
    discard peers[1].stepPeer(0.0, now) # receives P0 traffic and broadcasts SyncState
    sleep(2)
    discard peers[0].stepPeer(0.0, now) # applies SyncState (tick 3) and preempts to term 3
    sleep(2)
    discard peers[1].stepPeer(0.0, now)
    discard peers[2].stepPeer(0.0, now)

    check:
      peers[0].sim == expectedSim
      peers[1].sim == expectedSim
      peers[2].sim == expectedSim
      peers[0].sim.simTick == 3
      peers[0].net.leaderId == 0
      peers[1].net.leaderId == 0
      peers[2].net.leaderId == 0
      peers[0].net.leaderTerm == 3
      peers[1].net.leaderTerm == 3
      peers[2].net.leaderTerm == 3

  test "Bully restarts election on CoordinatorTimeout when higher candidate crashes":
    var
      now = 120.0
      peers = initPeerMesh(peerCount = 3, nowSec = now, leaderOrder = @[0, 1, 2])
    defer:
      peers.closeAll()

    now += PeerDisconnectTimeout + 0.01
    discard peers[2].stepPeer(0.0, now)
    sleep(2)
    discard peers[1].stepPeer(0.0, now) # P1 replies OK and enters Electing
    sleep(2)
    discard peers[2].stepPeer(0.0, now) # P2 receives OK -> WaitingCoord
    check:
      peers[1].net.electionState == ElectionActive
      peers[2].net.electionState == WaitingForLeader

    # P1 crashes before becoming Coordinator; P2 times out and elects itself.
    now += CoordinatorTimeout + 0.01
    discard peers[2].stepPeer(0.0, now)
    check peers[2].net.electionState == ElectionActive

    now += ElectionTimeout + 0.01
    discard peers[2].stepPeer(0.0, now)
    check:
      peers[2].net.leaderId == 2
      peers[2].net.leaderTerm == 2
      peers[2].net.electionState == Settled

  test "dropHalfOutboundInputs executes locally while randomly dropping outbound inputs":
    var
      now = 140.0
      peers = initPeerMesh(peerCount = 2, nowSec = now)
    defer:
      peers.closeAll()

    peers[1].net.dropHalfOutboundInputs = true

    var
      localTicks = 0
      localWithInput = 0
      remoteTicks = 0
      remoteWithInput = 0
      sawSyncState = false

    proc recordEvents(events: seq[NetEvent], isLocal: bool) =
      for ev in events:
        case ev
        of TickReady(inputs):
          if isLocal:
            inc localTicks
            if inputs.getOrDefault(1).len == 1:
              inc localWithInput
          else:
            inc remoteTicks
            if inputs.getOrDefault(1).len == 1:
              inc remoteWithInput
        of StateSynced:
          if isLocal:
            sawSyncState = true
        else:
          discard

    for i in 0 ..< 32:
      now += TickInterval
      let action = if i mod 2 == 0: MoveLeft else: MoveRight
      recordEvents(peers[0].stepPeer(TickInterval, now), isLocal = false)
      recordEvents(peers[1].stepPeer(TickInterval, now, @[moveAction(action)]), isLocal = true)
      sleep(2)
      recordEvents(peers[0].stepPeer(0.0, now), isLocal = false)
      recordEvents(peers[1].stepPeer(0.0, now), isLocal = true)
      sleep(2)
      recordEvents(peers[1].stepPeer(0.0, now), isLocal = true)

    check:
      localTicks == 32
      localWithInput == 32
      remoteTicks == 32
      remoteWithInput > 0
      remoteWithInput < remoteTicks
      sawSyncState

    # Disabling the toggle lets both peers stay in lockstep without further desync.
    peers[1].net.dropHalfOutboundInputs = false
    peers.pumpLockstepTick(now)
    peers.pumpLockstepTick(now)
    check:
      peers[0].sim == peers[1].sim
      hash(peers[0].sim) == hash(peers[1].sim)
