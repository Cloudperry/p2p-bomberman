## Simple end-to-end test covering TCP matchmaking, UDP NAT probing,
## P2P UDP hole punching / handshaking, and transition into lockstep `Playing`.

import std/os
import pkg/unittest2
import GameNetworking, GameSimulation, Matchmaker

type
  TestClient = object
    net: GameNet
    sim: GameSim

proc stepClient(client: var TestClient, dt: float, nowSec: float) =
  var frameData = FrameData()
  for event in client.net.updateNetwork(
    client.sim.simTick,
    client.sim.currentChecksum(),
    frameData.pendingInputs,
    dt,
    nowSec = nowSec,
  ):
    case event
    of MatchStarted(playerIds):
      client.sim.initSimulation(playerIds)
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())
    of PeerExpired(peerId):
      client.sim.killPlayer(peerId)
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())
    of StateSynced(syncedSim):
      client.sim = syncedSim
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())
    of SyncRequested:
      client.net.broadcastSyncState(client.sim)
    of TickReady(inputsForTick):
      client.sim.stepTick(frameData, inputsForTick)
      client.net.recordChecksum(client.sim.simTick, client.sim.currentChecksum())

suite "Matchmaking to P2P gameplay flow":
  test "two clients matchmake, hole-punch over UDP, and enter lockstep play":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0, probePort = 0)
      clientA = TestClient(
        net: initGameNet("127.0.0.1", server.tcpPort, probePort = server.udpPort)
      )
      clientB = TestClient(
        net: initGameNet("127.0.0.1", server.tcpPort, probePort = server.udpPort)
      )
      now = 1.0
    defer:
      clientA.net.close()
      clientB.net.close()
      server.close()

    clientA.net.startMatchmaking(lobbySize = 2, nowSec = now)
    clientB.net.startMatchmaking(lobbySize = 2, nowSec = now)

    for _ in 0 ..< 40:
      if clientA.net.phase == Playing and clientB.net.phase == Playing:
        break
      now += 0.05
      server.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      clientB.stepClient(0.0, now)
      sleep(2)

    check:
      clientA.net.phase == Playing
      clientB.net.phase == Playing
      clientA.net.probeConfirmed
      clientB.net.probeConfirmed
      clientA.net.allPeersHandshaked()
      clientB.net.allPeersHandshaked()
      clientA.net.serverConn == nil
      clientB.net.serverConn == nil
      clientA.net.myId != clientB.net.myId
      clientA.net.leaderId == clientB.net.leaderId
      clientA.net.leaderOrder == clientB.net.leaderOrder
      clientA.sim.players.len == 2
      clientA.sim == clientB.sim

    # Step one lockstep gameplay tick directly peer-to-peer after matchmaker disconnect.
    now += TickInterval
    clientA.stepClient(TickInterval, now)
    clientB.stepClient(TickInterval, now)
    sleep(2)
    clientA.stepClient(0.0, now)
    clientB.stepClient(0.0, now)

    check:
      clientA.sim.simTick == 1
      clientB.sim.simTick == 1
      clientA.sim.currentChecksum() == clientB.sim.currentChecksum()

    clientA.net.returnToIdle()
    clientB.net.returnToIdle()
    check:
      clientA.net.phase == Idle
      clientB.net.phase == Idle
      not clientA.net.allPeersHandshaked()
      not clientB.net.allPeersHandshaked()
