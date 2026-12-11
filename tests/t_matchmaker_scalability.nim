## Headless load test for matchmaker connection, queueing, and lobby formation.

import std/os
import pkg/unittest2
import Matchmaker, MatchmakerProtocol, NetCommon

const
  LobbySize = 4
  MaxLoadTestMs = 10_000.0
  ConnectBatchSize = 50

type
  LoadResult = object
    elapsedMs: float
    matchFoundCount: int
    startHolePunchCount: int
    invalidMatchFoundCount: int
    invalidStartHolePunchCount: int

proc runLoadTest(clientCount: int): LoadResult =
  var
    server = initMatchmakerServer("127.0.0.1", port = 0)
    clients: seq[TcpMatchConn]
  defer:
    for conn in clients:
      conn.close()
    server.close()

  let startedAt = monotonicNowSec()
  for i in 0..<clientCount:
    let conn = connectTcpMatchmaker("127.0.0.1", server.port)
    clients.add(conn)
    if not conn.sendMsg(FindGame(
      localHost: "",
      localPort: 10_000 + i,
      probeToken: 0'u64,
      lobbySize: LobbySize.uint8,
    )):
      raise newException(IOError, "Failed to queue load-test client")
    if (i + 1) mod ConnectBatchSize == 0:
      server.stepMatchmaker(nowSec = 1.0 + i.float * 0.01)

  var
    matchFoundPerClient = newSeq[bool](clientCount)
    startHolePunchPerClient = newSeq[bool](clientCount)
  let drainNow = 1.0 + clientCount.float * 0.01 +
    ProbeWaitTimeout + 0.1
  for tick in 0..<1_000:
    server.stepMatchmaker(nowSec = drainNow)

    for i, conn in clients:
      for msg in conn.pollMsgs():
        case msg
        of MatchFound(_, peers):
          if matchFoundPerClient[i]:
            inc result.invalidMatchFoundCount
          elif peers.len == LobbySize:
            inc result.matchFoundCount
            matchFoundPerClient[i] = true
          else:
            inc result.invalidMatchFoundCount
        of StartHolePunch:
          if startHolePunchPerClient[i]:
            inc result.invalidStartHolePunchCount
          else:
            inc result.startHolePunchCount
            startHolePunchPerClient[i] = true
        else:
          discard

    if result.matchFoundCount == clientCount and
        result.startHolePunchCount == clientCount:
      break
    sleep(1)

  result.elapsedMs = (monotonicNowSec() - startedAt) * 1_000.0

suite "Matchmaker scalability":
  test "100, 500, and 1000 clients queue and form lobbies":
    for clientCount in [100, 500, 1000]:
      let load = runLoadTest(clientCount)
      echo "matchmaker load: ", clientCount, " clients in ",
        load.elapsedMs, " ms"

      check:
        load.matchFoundCount == clientCount
        load.startHolePunchCount == clientCount
        load.invalidMatchFoundCount == 0
        load.invalidStartHolePunchCount == 0
        load.elapsedMs < MaxLoadTestMs
