## Deterministic grid simulation for the P2P Bomberman base game.
## Independent of Raylib rendering and socket/network transport.

import std/[algorithm, hashes, sequtils, tables]
import pkg/vmath
import ./Input

type
  ActionNames* = enum
    MoveUp
    MoveDown
    MoveLeft
    MoveRight

  Player* = object ## Simulated player state on the Bomberman grid.
    id*: int
    gridPos*: IVec2

  FrameData* = object ## Temporary per-frame input collection andframe input collection and action playback state.
    pendingInputs*: TickInputs[ActionNames]
    currentPlayer*: int
    movePlayer*: seq[IVec2]

  GameSim* = object ## Deterministic simulation state shared across lockstep ticks.
    players*: seq[Player]
    simTick*: uint64

const
  GridCols* = 13
  GridRows* = 11
  TickInterval* = 0.08

  actions*: Actions[ActionNames, FrameData] = {
    MoveUp: Action[FrameData](BoolAction(boolFn: proc(ctx: var FrameData, pressed: bool) =
      if pressed: ctx.movePlayer[ctx.currentPlayer] = ivec2(0, -1)
    )),
    MoveDown: Action[FrameData](BoolAction(boolFn: proc(ctx: var FrameData, pressed: bool) =
      if pressed: ctx.movePlayer[ctx.currentPlayer] = ivec2(0, 1)
    )),
    MoveLeft: Action[FrameData](BoolAction(boolFn: proc(ctx: var FrameData, pressed: bool) =
      if pressed: ctx.movePlayer[ctx.currentPlayer] = ivec2(-1, 0)
    )),
    MoveRight: Action[FrameData](BoolAction(boolFn: proc(ctx: var FrameData, pressed: bool) =
      if pressed: ctx.movePlayer[ctx.currentPlayer] = ivec2(1, 0)
    )),
  }.toTable

func isWalkable*(cell: IVec2): bool =
  ## Returns true if `cell` is inside the arena bounds and not an indestructible pillar.
  if cell.x <= 0 or cell.x >= GridCols - 1 or cell.y <= 0 or cell.y >= GridRows - 1:
    return false
  if cell.x mod 2 == 0 and cell.y mod 2 == 0:
    return false
  true

func spawnPosForPlayer*(id: int): IVec2 =
  ## Returns the deterministic corner spawn cell for player `id`.
  case id mod 4
  of 0: ivec2(1, 1)
  of 1: ivec2(GridCols - 2, GridRows - 2)
  of 2: ivec2(GridCols - 2, 1)
  else: ivec2(1, GridRows - 2)

proc initSimulation*(sim: var GameSim, playerIds: openArray[int]) =
  ## Resets `sim` to tick 0 and spawns players in deterministic sorted ID order.
  sim.simTick = 0
  sim.players = playerIds.sorted().mapIt(Player(
    id: it,
    gridPos: spawnPosForPlayer(it),
  ))

func currentChecksum*(sim: GameSim): uint64 =
  ## Computes a deterministic checksum of the current simulation state.
  var h: Hash = 0
  h = h !& hash(sim.simTick)
  for p in sim.players:
    h = h !& hash(p.id)
    h = h !& hash(p.gridPos.x)
    h = h !& hash(p.gridPos.y)
  result = cast[uint64](!$h)

proc stepTick*(
  sim: var GameSim,
  frameData: var FrameData,
  inputsForTick: Table[int, TickInputs[ActionNames]],
) =
  ## Advances the simulation by one deterministic tick using each player's `TickInputs`
  ## and `frameData` as scratch playback state.
  frameData.movePlayer = newSeq[IVec2](sim.players.len)
  for i, p in sim.players:
    frameData.currentPlayer = i
    if p.id in inputsForTick:
      actions.play(frameData, inputsForTick[p.id])

  for i, p in sim.players.mpairs:
    let candidate = p.gridPos + frameData.movePlayer[i]
    if candidate.isWalkable():
      p.gridPos = candidate
  inc sim.simTick
