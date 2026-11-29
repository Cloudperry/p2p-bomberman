## Unit tests for deterministic `GameSimulation` execution and checksumming
## across different player/packet arrival orders.

import std/tables
import pkg/[unittest2, vmath]
import GameSimulation, Input

func moveAction(action: ActionNames): StoredAction[ActionNames] =
  StoredAction[ActionNames](name: action, args: BoolInput(boolVal: true))

suite "GameSimulation determinism":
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
    # TODO: Expand this test once the core Bomberman gameplay logic is implemented
    # (bomb placement, fuse countdowns, chain explosions, destructible tiles,
    # powerup spawns/pickups, and simultaneous tile/explosion interactions) so
    # conflicting multi-player actions on the same tick are verified to resolve
    # identically under any `Table` insertion order and to be covered by `currentChecksum()`.
    var
      simA: GameSim
      simB: GameSim
    simA.initSimulation([0, 1, 2, 3])
    simB.initSimulation([3, 2, 1, 0])

    let script: seq[array[4, TickInputs[ActionNames]]] = @[
      [
        @[moveAction(MoveRight)],
        @[moveAction(MoveLeft)],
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
