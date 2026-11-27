## Action-mapped input and replay system adapted from `nim-fps-game/src/Input.nim`
## to use `vmath` vectors and Nim 2.4 sum types.

import std/[strformat, tables, times]
import pkg/vmath
import ./[CompactFlatty, CircularBuffer]

# Re-export `toFlatty`/`fromFlatty` so callers instantiating generic replay and
# state-storage procs always resolve the compact enum overloads.
export toFlatty, fromFlatty

const replayBufSize = 1024

type
  BoolActionFn* = proc(active: bool)
  FloatActionFn* = proc(value: float)
  Vec2ActionFn* = proc(value: Vec2)

  ActionArgs* = object
    case
    of BoolInput:
      boolVal*: bool
    of FloatInput:
      floatVal*: float
    of Vector2Input:
      vec2Val*: Vec2

  Action* = object
    runOnlyWhenNonZero*: bool = true
    case
    of BoolAction:
      boolFn*: BoolActionFn
    of FloatAction:
      floatFn*: FloatActionFn
    of Vector2Action:
      vec2Fn*: Vec2ActionFn

  Actions*[A: enum] = Table[A, Action]
  StoredAction*[A: enum] = object
    name*: A
    args*: ActionArgs

  ReplayBuffer*[N: static int, A] = CircularBuffer[replayBufSize, StoredAction[A]]

proc getReplayFilename*[O: enum | object](
    storableObjectName: typedesc[O], replayName: string
): string =
  fmt"{replayName}.{$storableObjectName}.replay"

proc `==`*(a1, a2: ActionArgs): bool =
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

proc run(action: Action, i: ActionArgs): bool =
  case action
  of BoolAction(fn):
    case i
    of BoolInput(v):
      if not action.runOnlyWhenNonZero or v != bool.default:
        fn()(v)
        return true
    else:
      discard
  of FloatAction(fn):
    case i
    of FloatInput(v):
      if not action.runOnlyWhenNonZero or v != float.default:
        fn()(v)
        return true
    else:
      discard
  of Vector2Action(fn):
    case i
    of Vector2Input(v):
      if not action.runOnlyWhenNonZero or v != Vec2.default:
        fn()(v)
        return true
    else:
      discard
  return false

type InputsToActions*[A: enum, I] = Table[I, A]

proc readInputsAndStoreActions*[A, I: enum, T](
    actions: Actions[A],
    inputsToActions: InputsToActions[A, I],
    reader: proc(inputName: I): T,
): seq[StoredAction[A]] =
  for inputName, actionName in inputsToActions.pairs:
    if actionName in actions:
      let input = reader(inputName).wrapInput()
      let actionExecuted = actions[actionName].run(input)
      if actionExecuted:
        result.add StoredAction[A](name: actionName, args: input)

proc play*[A](actions: Actions[A], storedActions: seq[StoredAction[A]]): bool =
  for storedAction in storedActions:
    result = result or actions[storedAction.name].run(storedAction.args)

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
