## Simple end-to-end test covering TCP matchmaking, UDP NAT probing,
## P2P UDP hole punching / handshaking, matchmaker failover, and transition
## into lockstep `Playing`.

import std/[hashes, net, os, tables]
import pkg/unittest2
import GameNetworking, GameSimulation, Matchmaker, MatchmakerProtocol

type
  TestClient = object
    net: GameNet
    sim: GameSim

proc initTestClient(server: MatchmakerServer): TestClient =
  TestClient(net: initGameNet("127.0.0.1", server.port))

proc initTestClient(targets: openArray[MatchmakerTarget]): TestClient =
  TestClient(net: initGameNet(targets))

proc serverTarget(server: MatchmakerServer): MatchmakerTarget =
  initMatchmakerTarget("127.0.0.1", server.port)

proc unusedLocalPort(): int =
  let sock = newTcpListenSocket("127.0.0.1", 0)
  let (_, port) = sock.getLocalAddr()
  sock.close()
  result = port.int

proc stepClient(client: var TestClient, dt: float, nowSec: float) =
  var frameData = FrameData()
  for event in client.net.updateNetwork(
    client.sim.simTick,
    hash(client.sim),
    frameData.pendingInputs,
    dt,
    nowSec = nowSec,
  ):
    case event
    of MatchStarted(playerIds):
      client.sim.initSimulation(playerIds)
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of PeerExpired(peerId):
      client.sim.killPlayer(peerId)
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of StateSynced(syncedSim):
      client.sim = syncedSim
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))
    of SyncRequested:
      client.net.broadcastSyncState(client.sim)
    of TickReady(inputsForTick):
      client.sim.stepTick(frameData, inputsForTick)
      client.net.recordChecksum(client.sim.simTick, hash(client.sim))

suite "Matchmaking to P2P gameplay flow":
  test "parseMatchmakerTarget parses host and host:port and rejects malformed entries":
    let
      hostOnly = parseMatchmakerTarget("127.0.0.1", defaultPort = 1999)
      hostPort = parseMatchmakerTarget(" 127.0.0.1:2001 ")
      namedHost = parseMatchmakerTarget("localhost:2002")
    check:
      hostOnly.host == "127.0.0.1"
      hostOnly.endpoint.port == 1999
      hostPort.host == "127.0.0.1"
      hostPort.endpoint.port == 2001
      namedHost.host == "localhost"
      namedHost.endpoint.port == 2002

    expect ValueError:
      discard parseMatchmakerTarget("")
    expect ValueError:
      discard parseMatchmakerTarget(":1999")
    expect ValueError:
      discard parseMatchmakerTarget("127.0.0.1:")
    expect ValueError:
      discard parseMatchmakerTarget("127.0.0.1:0")
    expect ValueError:
      discard parseMatchmakerTarget("127.0.0.1:70000")
    expect ValueError:
      discard parseMatchmakerTarget("127.0.0.1:1999/2000")

  test "two clients matchmake, hole-punch over UDP, and enter lockstep play":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0)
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
      hash(clientA.sim) == hash(clientB.sim)

    clientA.net.returnToIdle()
    clientB.net.returnToIdle()
    check:
      clientA.net.phase == Idle
      clientB.net.phase == Idle
      not clientA.net.allPeersHandshaked()
      not clientB.net.allPeersHandshaked()

  test "StartHolePunch without a roster leaves the client able to search":
    var
      server = initMatchmakerServer("127.0.0.1", port = 0)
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
      server = initMatchmakerServer("127.0.0.1", port = 0)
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

  test "clients skip an unreachable primary matchmaker and match on the backup":
    let deadPort = unusedLocalPort()
    var
      backup = initMatchmakerServer("127.0.0.1", port = 0)
      targets = @[
        initMatchmakerTarget("127.0.0.1", deadPort),
        backup.serverTarget(),
      ]
      clientA = initTestClient(targets)
      clientB = initTestClient(targets)
      now = 1.0
    defer:
      clientA.net.close()
      clientB.net.close()
      backup.close()

    clientA.net.startMatchmaking(lobbySize = 2, nowSec = now)
    clientB.net.startMatchmaking(lobbySize = 2, nowSec = now)
    check:
      clientA.net.serverIdx == 1
      clientB.net.serverIdx == 1

    for _ in 0 ..< 40:
      if clientA.net.phase == Playing and clientB.net.phase == Playing:
        break
      now += 0.05
      backup.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      clientB.stepClient(0.0, now)
      sleep(2)

    check:
      clientA.net.phase == Playing
      clientB.net.phase == Playing

  test "queued client fails over on server disconnect and wraps back to the first server":
    var
      primary = initMatchmakerServer("127.0.0.1", port = 0)
      backup = initMatchmakerServer("127.0.0.1", port = 0)
      targets = @[primary.serverTarget(), backup.serverTarget()]
      clientA = initTestClient(targets)
      clientB = initTestClient(targets)
      now = 1.0
    defer:
      clientA.net.close()
      clientB.net.close()
      primary.close()
      backup.close()

    # Connect clientA to the last server (backup), then close backup so clientA
    # must immediately wrap back to server 0 (primary).
    clientA.net.phase = Searching
    clientA.net.lobbySize = 2
    clientA.net.serverIdx = 1
    clientA.net.connectAndQueue(now)
    for _ in 0 ..< 10:
      now += 0.05
      backup.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      if clientA.net.probeConfirmed:
        break
      sleep(2)
    require clientA.net.serverIdx == 1
    require clientA.net.probeConfirmed

    backup.close()
    clientB.net.startMatchmaking(lobbySize = 2, nowSec = now)
    require clientB.net.serverIdx == 0

    for _ in 0 ..< 40:
      if clientA.net.phase == Playing and clientB.net.phase == Playing:
        break
      now += 0.05
      primary.stepMatchmaker(now)
      clientA.stepClient(0.0, now)
      clientB.stepClient(0.0, now)
      sleep(2)

    check:
      clientA.net.serverIdx == 0
      clientA.net.phase == Playing
      clientB.net.phase == Playing
