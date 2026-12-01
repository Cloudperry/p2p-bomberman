## Simple end-to-end test covering TCP matchmaking, UDP NAT probing,
## P2P UDP hole punching / handshaking, and transition into lockstep `Playing`.

import std/[net, os, tables]
import pkg/flatty/binny
import pkg/unittest2
import GameNetworking, GameSimulation, Matchmaker, MatchmakerProtocol

type
  TestClient = object
    net: GameNet
    sim: GameSim

proc initTestClient(server: MatchmakerServer): TestClient =
  TestClient(net: initGameNet("127.0.0.1", server.tcpPort, probePort = server.udpPort))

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
      clientA = initTestClient(server)
      clientB = initTestClient(server)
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

  test "legacy MatchFound supplies peer addresses before hole punching":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0, probePort = 0)
      client = initTestClient(server)
      nextConnId = 1'u32
    defer:
      client.net.close()
      server.close()

    client.net.startMatchmaking(lobbySize = 2, nowSec = 1.0)
    let control = server.tcpServer.acceptClient(nextConnId)
    require control != nil
    defer: control.close()

    let
      remote = EndpointAddr(host: "127.0.0.1", port: 40000)
      roster = @[PeerEndpoint(id: 0, publicAddr: remote), PeerEndpoint(id: 1)]
      # The compact MatchFound discriminator is 5. The legacy layout then
      # writes the assigned ID, the placeholder leader ID, and the roster.
      payload = toFlatty((tag: 5'u8, yourId: 1, leaderId: 0, peers: roster))
    var frame = ""
    frame.addUint32(payload.len.uint32)
    frame.add(payload)
    control.socket.send(frame & MatchmakerMsg(StartHolePunch()).encode())
    client.stepClient(0.0, nowSec = 1.1)

    check:
      client.net.phase == HolePunching
      client.net.myId == 1
      client.net.peers.len == 1
      client.net.peers.getOrDefault(0).activeAddr == remote

  test "StartHolePunch without a roster leaves the client able to search":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0, probePort = 0)
      client = initTestClient(server)
      nextConnId = 1'u32
    defer:
      client.net.close()
      server.close()

    client.net.startMatchmaking(lobbySize = 2, nowSec = 1.0)
    let control = server.tcpServer.acceptClient(nextConnId)
    require control != nil
    defer: control.close()
    require control.sendMsg(StartHolePunch())
    client.stepClient(0.0, nowSec = 1.1)

    check:
      client.net.phase == Searching
      client.net.serverConn.closed

  test "a pregame disconnect returns the remaining peer to matchmaking":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0, probePort = 0)
      clientA = initTestClient(server)
      clientB = initTestClient(server)
      now = 1.0
    defer:
      clientA.net.close()
      clientB.net.close()
      server.close()

    clientA.net.startMatchmaking(lobbySize = 2, nowSec = now)
    clientB.net.startMatchmaking(lobbySize = 2, nowSec = now)
    for _ in 0..<40:
      now += 0.05
      server.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      if clientA.net.phase == HolePunching:
        break
      sleep(2)
    require clientA.net.phase == HolePunching
    clientB.net.close()

    for _ in 0..<40:
      now += 0.05
      server.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      if clientA.net.phase == Searching:
        break
      sleep(2)
    check:
      clientA.net.phase == Searching
      clientA.net.peers.len == 0

    clientB = initTestClient(server)
    clientB.net.startMatchmaking(lobbySize = 2, nowSec = now)
    for _ in 0..<60:
      now += 0.05
      server.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      clientB.stepClient(0.0, now)
      if clientA.net.phase == Playing and clientB.net.phase == Playing:
        break
      sleep(2)
    check:
      clientA.net.phase == Playing
      clientB.net.phase == Playing
