## Unit tests for deterministic `GameSimulation` execution and checksumming
## across different player/packet arrival orders.

import std/[options, tables]
import pkg/[unittest2, vmath]
import GameSimulation, Input

func moveAction(action: ActionNames): StoredAction[ActionNames] =
  StoredAction[ActionNames](name: action, args: BoolInput(boolVal: true))

func dropBombAction(): StoredAction[ActionNames] =
  StoredAction[ActionNames](name: DropBomb, args: BoolInput(boolVal: true))

suite "GameSimulation determinism":
  test "sole survivor wins and the completed simulation stays frozen":
    var sim: GameSim
    sim.initSimulation([0, 1])
    sim.players[0].isAlive = false
    sim.players[1].gridPos = ivec2(5, 1)
    sim.bombs.add(Bomb(
      ownerId: 1,
      gridPos: ivec2(5, 1),
      detonatesAtTick: sim.simTick + 1,
    ))
    let winnerPos = sim.players[1].gridPos
    var frameData = FrameData()

    check:
      sim.winnerId() == some(1)
      sim.players[1].isAlive

    sim.stepTick(frameData, {1: @[moveAction(MoveRight)]}.toTable)

    check:
      sim.simTick == 1
      sim.winnerId() == some(1)
      sim.players[1].gridPos == winnerPos
      sim.players[1].isAlive
      sim.bombs.len == 1

    sim.players[1].isAlive = false
    check sim.winnerId().isNone

  test "initSimulation produces identical state regardless of playerIds order":
    var
      simForward: GameSim
      simShuffled: GameSim
    simForward.initSimulation([0, 1, 2, 3])
    simShuffled.initSimulation([3, 1, 0, 2])

    check:
      simForward == simShuffled
      simForward.currentChecksum() == simShuffled.currentChecksum()

  test "stepTick is deterministic regardless of Table input insertion order":
    # Each peer inserts local and remote `PeerInput`s into `tickInputs[tick]` in
    # network arrival order, so `Table` iteration order can differ across peers.
    #
    var
      simA: GameSim
      simB: GameSim
    simA.initSimulation([0, 1, 2, 3])
    simB.initSimulation([3, 2, 1, 0])

    let script: seq[array[4, TickInputs[ActionNames]]] = @[
      [
        @[dropBombAction(), moveAction(MoveRight)],
        @[dropBombAction(), moveAction(MoveLeft)],
        @[moveAction(MoveDown)],
        @[moveAction(MoveUp)],
      ],
      [
        # Multiple actions in one tick (`MoveDown` overrides `MoveRight`) into pillar `(2, 2)`
        @[moveAction(MoveRight), moveAction(MoveDown)],
        @[moveAction(MoveDown)], # blocked by bottom wall `(10, 10)`
        @[moveAction(MoveLeft), moveAction(MoveDown)],
        @[moveAction(MoveUp)],
      ],
      [
        @[moveAction(MoveRight)],
        @[moveAction(MoveLeft)],
        @[],
        @[moveAction(MoveUp), moveAction(MoveRight)],
      ],
    ]

    for tickActions in script:
      var
        inputsForward: Table[int, TickInputs[ActionNames]]
        inputsReverse: Table[int, TickInputs[ActionNames]]
      for id in [0, 1, 2, 3]:
        inputsForward[id] = tickActions[id]
      for id in [3, 2, 1, 0]:
        inputsReverse[id] = tickActions[id]

      var
        frameA = FrameData()
        frameB = FrameData()
      simA.stepTick(frameA, inputsForward)
      simB.stepTick(frameB, inputsReverse)

      check:
        simA == simB
        simA.currentChecksum() == simB.currentChecksum()

    check:
      simA.simTick == 3
      simA.players[0].gridPos == ivec2(3, 1)
      simA.players[1].gridPos == ivec2(9, 9)
      simA.players[2].gridPos == ivec2(11, 3)
      simA.players[3].gridPos == ivec2(2, 7)
      simA.players[0].isAlive
      simA.players[1].isAlive
      simA.players[2].isAlive
      simA.players[3].isAlive
      simA.bombs.len == 2

  test "bomb limit, fuse, wall blocking, and elimination retain spectators":
    var sim: GameSim
    sim.initSimulation([0, 1, 2])
    sim.players[0].gridPos = ivec2(2, 1)
    sim.players[1].gridPos = ivec2(5, 1)
    sim.players[2].gridPos = ivec2(2, 3)

    var
      frameData = FrameData()
      dropInputs = {0: @[dropBombAction()]}.toTable
      idleInputs = initTable[int, TickInputs[ActionNames]]()
    sim.stepTick(frameData, dropInputs)
    check:
      sim.bombs.len == 1
      sim.bombs[0].detonatesAtTick == BombFuseTicks

    sim.players[0].gridPos = ivec2(4, 1)
    sim.stepTick(frameData, dropInputs)
    sim.players[0].gridPos = ivec2(6, 1)
    sim.stepTick(frameData, dropInputs)
    check sim.bombs.len == MaxBombsPerPlayer

    # Remove the second bomb so the first blast's damage and wall occlusion are isolated.
    sim.bombs.setLen(1)
    sim.players[0].gridPos = ivec2(2, 1)
    for _ in 0 ..< (BombFuseTicks.int - 4):
      sim.stepTick(frameData, idleInputs)
    check sim.bombs.len == 1

    let checksumBeforeExplosion = sim.currentChecksum()
    sim.stepTick(frameData, idleInputs)
    check:
      sim.bombs.len == 0
      sim.players.len == 3
      not sim.players[0].isAlive
      not sim.players[1].isAlive
      sim.players[2].isAlive
      ivec2(2, 2) notin sim.explosions[0].cells
      sim.currentChecksum() != checksumBeforeExplosion

    let checksumWithSurvivor = sim.currentChecksum()
    sim.players[2].isAlive = false
    check sim.currentChecksum() != checksumWithSurvivor

    let spectatorPosition = sim.players[1].gridPos
    sim.stepTick(frameData, {1: @[moveAction(MoveDown)]}.toTable)
    check:
      sim.players[1].gridPos == spectatorPosition
      not sim.players[1].isAlive
      sim.players.len == 3

  test "bombs block entry while the placing player can leave":
    var sim: GameSim
    sim.initSimulation([0, 1])
    sim.players[0].gridPos = ivec2(2, 1)
    sim.players[1].gridPos = ivec2(4, 1)

    var
      frameData = FrameData()
      dropAndMove = {0: @[dropBombAction(), moveAction(MoveRight)]}.toTable
      moveIntoBomb = {
        0: @[moveAction(MoveLeft)],
        1: @[moveAction(MoveLeft)],
      }.toTable
    sim.stepTick(frameData, dropAndMove)
    check:
      sim.bombs.len == 1
      sim.bombs[0].gridPos == ivec2(2, 1)
      sim.players[0].gridPos == ivec2(3, 1)

    sim.stepTick(frameData, moveIntoBomb)
    check:
      sim.players[0].gridPos == ivec2(3, 1)
      sim.players[1].gridPos == ivec2(3, 1)

    sim.stepTick(frameData, moveIntoBomb)
    check:
      sim.players[0].gridPos == ivec2(3, 1)
      sim.players[1].gridPos == ivec2(3, 1)
