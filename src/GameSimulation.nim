## Deterministic grid simulation for the P2P Bomberman base game.
## Independent of Raylib rendering and socket/network transport.

import std/[algorithm, hashes, options, sequtils, tables]
import pkg/vmath
import ./Input

type
  ActionNames* = enum
    MoveUp
    MoveDown
    MoveLeft
    MoveRight
    DropBomb

  Player* = object ## Simulated player state on the Bomberman grid.
    id*: int
    gridPos*: IVec2
    isAlive*: bool

  Bomb* = object ## A placed bomb and its deterministic simulation-tick fuse.
    ownerId*: int
    gridPos*: IVec2
    detonatesAtTick*: uint64

  Explosion* = object ## Active blast cells retained briefly for rendering and damage.
    cells*: seq[IVec2]
    expiresAtTick*: uint64

  FrameData* = object ## Temporary per-frame input collection andframe input collection and action playback state.
    pendingInputs*: TickInputs[ActionNames]
    currentPlayer*: int
    movePlayer*: seq[IVec2]
    dropBomb*: seq[bool]

  GameSim* = object ## Deterministic simulation state shared across lockstep ticks.
    players*: seq[Player]
    bombs*: seq[Bomb]
    explosions*: seq[Explosion]
    simTick*: uint64

const
  GridCols* = 13
  GridRows* = 11
  TickInterval* = 0.08
  BombFuseTicks* = 38'u64
  MaxBombsPerPlayer* = 2
  BombBlastRange* = 3
  ExplosionDurationTicks* = 8'u64

  BlastDirections: array[4, IVec2] = [
    ivec2(0, -1),
    ivec2(0, 1),
    ivec2(-1, 0),
    ivec2(1, 0),
  ]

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
    DropBomb: Action[FrameData](BoolAction(boolFn: proc(ctx: var FrameData, pressed: bool) =
      if pressed: ctx.dropBomb[ctx.currentPlayer] = true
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
  sim.bombs.setLen(0)
  sim.explosions.setLen(0)
  sim.players = playerIds.sorted().mapIt(Player(
    id: it,
    gridPos: spawnPosForPlayer(it),
    isAlive: true,
  ))

proc killPlayer(player: var Player) =
  player.isAlive = false

proc killPlayer*(sim: var GameSim, playerId: int) =
  ## Eliminates a player by ID while keeping their state for spectating.
  for player in sim.players.mitems:
    if player.id == playerId:
      player.killPlayer()
      return

func currentChecksum*(sim: GameSim): uint64 =
  ## Computes a deterministic checksum of the current simulation state.
  var h: Hash = 0
  h = h !& hash(sim.simTick)
  h = h !& hash(sim.players.len)
  for p in sim.players:
    h = h !& hash(p.id)
    h = h !& hash(p.gridPos.x)
    h = h !& hash(p.gridPos.y)
    h = h !& hash(p.isAlive)
  h = h !& hash(sim.bombs.len)
  for bomb in sim.bombs:
    h = h !& hash(bomb.ownerId)
    h = h !& hash(bomb.gridPos.x)
    h = h !& hash(bomb.gridPos.y)
    h = h !& hash(bomb.detonatesAtTick)
  h = h !& hash(sim.explosions.len)
  for explosion in sim.explosions:
    h = h !& hash(explosion.expiresAtTick)
    h = h !& hash(explosion.cells.len)
    for cell in explosion.cells:
      h = h !& hash(cell.x)
      h = h !& hash(cell.y)
  result = cast[uint64](!$h)

func winnerId*(sim: GameSim): Option[int] =
  ## Returns the sole living player's ID, or `none` when the game has no winner.
  var aliveCount = 0
  for player in sim.players:
    if player.isAlive:
      inc aliveCount
      if aliveCount > 1:
        return none(int)
      result = some(player.id)
  if aliveCount != 1:
    result = none(int)

func blastCells*(origin: IVec2): seq[IVec2] =
  ## Returns the bomb cell and its unobstructed cardinal blast cells.
  result.add(origin)
  for direction in BlastDirections:
    var cell = origin
    for distance in 1 .. BombBlastRange:
      cell = cell + direction
      if not cell.isWalkable():
        break
      result.add(cell)

func hasBombAt(sim: GameSim, cell: IVec2): bool =
  for bomb in sim.bombs:
    if bomb.gridPos == cell:
      return true

proc dropBombForPlayer(sim: var GameSim, player: Player) =
  var ownedBombCount = 0
  for bomb in sim.bombs:
    if bomb.ownerId == player.id:
      inc ownedBombCount
  if ownedBombCount < MaxBombsPerPlayer and not sim.hasBombAt(player.gridPos):
    sim.bombs.add(Bomb(
      ownerId: player.id,
      gridPos: player.gridPos,
      detonatesAtTick: sim.simTick + BombFuseTicks,
    ))

proc stepTick*(
  sim: var GameSim,
  frameData: var FrameData,
  inputsForTick: Table[int, TickInputs[ActionNames]],
) =
  ## Advances the simulation by one deterministic tick using each player's `TickInputs`
  ## and `frameData` as scratch playback state.
  if sim.winnerId().isSome:
    inc sim.simTick
    return

  frameData.movePlayer = newSeq[IVec2](sim.players.len)
  frameData.dropBomb = newSeq[bool](sim.players.len)
  for i, p in sim.players:
    frameData.currentPlayer = i
    if p.isAlive and p.id in inputsForTick:
      actions.play(frameData, inputsForTick[p.id])

  for i, p in sim.players:
    if p.isAlive and frameData.dropBomb[i]:
      sim.dropBombForPlayer(p)

  for i, p in sim.players.mpairs:
    if not p.isAlive:
      continue
    let candidate = p.gridPos + frameData.movePlayer[i]
    if candidate.isWalkable() and
        (candidate == p.gridPos or not sim.hasBombAt(candidate)):
      p.gridPos = candidate

  let nextTick = sim.simTick + 1
  var remainingBombs: seq[Bomb]
  for bomb in sim.bombs:
    if bomb.detonatesAtTick <= nextTick:
      sim.explosions.add(Explosion(
        cells: blastCells(bomb.gridPos),
        expiresAtTick: nextTick + ExplosionDurationTicks,
      ))
    else:
      remainingBombs.add(bomb)
  sim.bombs = remainingBombs

  var activeExplosions: seq[Explosion]
  for explosion in sim.explosions:
    if explosion.expiresAtTick > nextTick:
      activeExplosions.add(explosion)
  sim.explosions = activeExplosions

  for player in sim.players.mitems:
    if player.isAlive:
      for explosion in sim.explosions:
        if player.gridPos in explosion.cells:
          player.killPlayer()
          break

  inc sim.simTick
