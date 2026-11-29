## Action-mapped input and replay primitives using `vmath` vectors and Nim 2.4 sum types.

import std/[strformat, tables]
import pkg/vmath
import ./[CompactFlatty, CircularBuffer]

# Re-export `toFlatty`/`fromFlatty` so callers instantiating generic replay and
# state-storage procs always resolve the compact enum overloads, and re-export
# `CircularBuffer` helpers for `ReplayBuffer` users.
export toFlatty, fromFlatty, CircularBuffer

type
  BoolActionFn*[Ctx] = proc(ctx: var Ctx, active: bool) {.nimcall.}
  FloatActionFn*[Ctx] = proc(ctx: var Ctx, value: float) {.nimcall.}
  Vec2ActionFn*[Ctx] = proc(ctx: var Ctx, value: Vec2) {.nimcall.}

  ActionArgs* = object
    case
    of BoolInput:
      boolVal*: bool
    of FloatInput:
      floatVal*: float
    of Vector2Input:
      vec2Val*: Vec2

  # TODO: Add an ordinal input-context system so actions can be scoped to specific
  # contexts (or all contexts) and receive the triggering context in their callbacks
  # instead of threading player/actor identity through the mutable `Ctx` object.
  Action*[Ctx] = object
    runOnlyWhenNonZero*: bool = true
    case
    of BoolAction:
      boolFn*: BoolActionFn[Ctx]
    of FloatAction:
      floatFn*: FloatActionFn[Ctx]
    of Vector2Action:
      vec2Fn*: Vec2ActionFn[Ctx]

  Actions*[A: enum, Ctx] = Table[A, Action[Ctx]]
  InputsToActions*[A: enum, I] = Table[I, A]

  StoredAction*[A: enum] = object
    name*: A
    args*: ActionArgs

  TickInputs*[A: enum] = seq[StoredAction[A]]
  ReplayBuffer*[N: static int, A: enum] = CircularBuffer[N, TickInputs[A]]

proc getReplayFilename*[O: enum | object](
    storableObjectName: typedesc[O], replayName: string
): string =
  fmt"{replayName}.{$storableObjectName}.replay"

func `==`*(a1, a2: ActionArgs): bool =
  case a1
  of BoolInput(v1):
    case a2
    of BoolInput(v2): v1 == v2
    else: false
  of FloatInput(v1):
    case a2
    of FloatInput(v2): v1 == v2
    else: false
  of Vector2Input(v1):
    case a2
    of Vector2Input(v2): v1 == v2
    else: false

proc wrapInput[T](val: T): ActionArgs =
  when T is bool:
    result = BoolInput(boolVal: val)
  elif T is float:
    result = FloatInput(floatVal: val)
  elif T is Vec2:
    result = Vector2Input(vec2Val: val)
  else:
    {.error: "Unsupported input value type".}

func shouldTrigger[Ctx](action: Action[Ctx], args: ActionArgs): bool =
  if not action.runOnlyWhenNonZero:
    return true
  else:
    return case args
    of BoolInput(v): v != bool.default
    of FloatInput(v): v != float.default
    of Vector2Input(v): v != Vec2.default

proc run[Ctx](action: Action[Ctx], ctx: var Ctx, args: ActionArgs): bool =
  if not action.shouldTrigger(args):
    return false
  case action
  of BoolAction(fn):
    case args
    of BoolInput(v):
      (fn)(ctx, v)
      return true
    else:
      discard
  of FloatAction(fn):
    case args
    of FloatInput(v):
      (fn)(ctx, v)
      return true
    else:
      discard
  of Vector2Action(fn):
    case args
    of Vector2Input(v):
      (fn)(ctx, v)
      return true
    else:
      discard
  false

proc addOrReplace*[A: enum](dest: var TickInputs[A], action: StoredAction[A]) =
  ## Appends `action` to `dest`, replacing any earlier entry with the same `name`
  ## so repeated triggers within one tick keep only the latest value in press order.
  for i in countdown(dest.high, 0):
    if dest[i].name == action.name:
      dest.delete(i) # Can be replaced with dest[i].args = action.args if order within tick doesn't matter
      break
  dest.add action

proc mapInputsToActionsAndStore*[A, I: enum, Ctx, T](
  actions: Actions[A, Ctx],
  dest: var TickInputs[A],
  inputsToActions: InputsToActions[A, I],
  reader: proc(inputName: I): T {.nimcall.},
) =
  ## Samples hardware inputs via `reader` and merges any triggered actions into `dest`
  ## without executing their callbacks.
  for inputName, actionName in inputsToActions.pairs:
    if actionName in actions:
      let args = reader(inputName).wrapInput()
      if actions[actionName].shouldTrigger(args):
        dest.addOrReplace StoredAction[A](name: actionName, args: args)

proc play*[A: enum, Ctx](
    actions: Actions[A, Ctx],
    ctx: var Ctx,
    storedActions: TickInputs[A],
): bool {.discardable.} =
  ## Executes every action in `storedActions` against `ctx` in order.
  ## Returns true if at least one action ran.
  for storedAction in storedActions:
    if storedAction.name in actions:
      if actions[storedAction.name].run(ctx, storedAction.args):
        result = true

type StateStorage* = object
  stateFilename: string

proc getDataBlobFilename*[O: object](
    storableObjectName: typedesc[O], dataBlobName: string
): string =
  fmt"{dataBlobName}.{$storableObjectName}.bin"

proc initStateStorage*[S: object](dataBlobName: string): StateStorage =
  StateStorage(stateFilename: S.getDataBlobFilename(dataBlobName))

proc saveState*[S: object](ss: StateStorage, so: S) =
  let stateFileBytes = toFlatty(so)
  writeFile(ss.stateFilename, stateFileBytes)

proc loadState*[S: object](ss: StateStorage, stateObjectT: typedesc[S]): S =
  let stateFileBytes = readFile(ss.stateFilename)
  return stateFileBytes.fromFlatty(S)
