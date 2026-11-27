## Action-mapped input and replay system adapted from `nim-fps-game/src/Input.nim`
## to use `vmath` vectors and Nim 2.4 sum types.

import std/[monotimes, streams, strformat, tables, times]
import pkg/vmath
import ./CompactFlatty

# Re-export `toFlatty`/`fromFlatty` so callers instantiating generic replay and
# state-storage procs always resolve the compact enum overloads.
export toFlatty, fromFlatty

const replayBufSize = 1024

type
  CircularBuffer*[N: Natural, T] = object
    data*: array[N, T]
    i*: Natural = 0

  BoolActionFn* = proc(active: bool)
  FloatActionFn* = proc(value: float)
  Vec2ActionFn* = proc(value: Vec2)
  MonoTimeActionFn* = proc(value: MonoTime)

  ActionInputs* = object
    case
    of BoolInput:
      boolVal*: bool
    of FloatInput:
      floatVal*: float
    of Vector2Input:
      vec2Val*: Vec2
    of MonoTimeInput:
      monoTimeVal*: MonoTime

  Action* = object
    runOnlyWhenNonZero*: bool = true
    case
    of BoolAction:
      boolFn*: BoolActionFn
    of FloatAction:
      floatFn*: FloatActionFn
    of Vector2Action:
      vec2Fn*: Vec2ActionFn
    of MonoTimeAction:
      monoTimeFn*: MonoTimeActionFn

  Actions*[A: enum] = Table[A, Action]
  RecordedAction*[A: enum] = object
    tickN*: uint64
    inputs*: ActionInputs
    actionName*: A

  ReplayBuffer*[A: enum] = CircularBuffer[replayBufSize, RecordedAction[A]]
  ReplaySystem*[A] = object
    buf*: ReplayBuffer[A]
    actions*: Actions[A]
    replayStream*: FileStream
    case
    of InputOnly, Recorder:
      discard
    of Player:
      lastPlayedI*: int = -1

proc push*[N, T](b: var CircularBuffer[N, T], v: T) =
  b.data[b.i] = v
  b.i += 1
  b.i = b.i mod b.data.len

iterator range*[N, T](b: CircularBuffer[N, T], iStart, iEnd: Natural): T =
  var i = iStart
  while true:
    yield b.data[i]
    if i == iEnd:
      break
    i += 1
    i = i mod b.data.len

proc getReplayFilename*[O: enum | object](
    storableObjectName: typedesc[O], replayName: string
): string =
  fmt"{replayName}.{$storableObjectName}.replay"

proc initReplayRecorder*[A](replayName: string, actions: Actions[A]): ReplaySystem[A] =
  let filename = A.getReplayFilename(replayName)
  ReplaySystem[A](Recorder(
    replayStream: newFileStream(filename, fmAppend),
    actions: actions,
  ))

proc `==`*(a1, a2: ActionInputs): bool =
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
  of MonoTimeInput(v1):
    case a2
    of MonoTimeInput(v2): v1 == v2
    else: false

proc `==`*[A](r1, r2: ReplaySystem[A]): bool =
  if r1.buf != r2.buf or r1.replayStream != r2.replayStream:
    return false
  case r1
  of InputOnly:
    case r2
    of InputOnly: true
    else: false
  of Recorder:
    case r2
    of Recorder: true
    else: false
  of Player(i1):
    case r2
    of Player(i2): i1 == i2
    else: false

proc writeFile[A](rs: var ReplaySystem[A]) =
  if rs.buf.i != 0:
    for i in rs.buf.i ..< replayBufSize:
      rs.buf.data[i] = RecordedAction[A].default
  let replayBufBytes = toFlatty(rs.buf)
  rs.replayStream.write(replayBufBytes)

proc recordActionAndFlushToFile[A](
    rs: var ReplaySystem[A], action: sink RecordedAction[A]
) =
  rs.buf.push action
  if rs.buf.i == 0:
    rs.writeFile()

proc deinit*[A](rs: var ReplaySystem[A]) =
  case rs
  of Recorder:
    if rs != ReplaySystem[A].default and rs.buf.i != 0:
      rs.writeFile()
  of InputOnly, Player:
    discard
  if not rs.replayStream.isNil:
    rs.replayStream.close()

proc wrapInput[T](val: T): ActionInputs =
  when T is bool:
    result = BoolInput(boolVal: val)
  elif T is float:
    result = FloatInput(floatVal: val)
  elif T is Vec2:
    result = Vector2Input(vec2Val: val)
  elif T is MonoTime:
    result = MonoTimeInput(monoTimeVal: val)
  else:
    {.error: "Unsupported input value type".}

proc run(action: Action, i: ActionInputs): bool =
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
  of MonoTimeAction(fn):
    case i
    of MonoTimeInput(v):
      if not action.runOnlyWhenNonZero or v != MonoTime.default:
        fn()(v)
        return true
    else:
      discard
  false

type InputsToActions*[A: enum, I] = Table[I, A]

proc addRecordingInputReader*[A, I: enum, T](
    rs: var ReplaySystem[A],
    inputsToActions: InputsToActions[A, I],
    reader: proc(inputName: I): T,
    tickN: uint64,
    deltaTime: float,
    recordingEnabled: bool,
) =
  for inputName, actionName in inputsToActions.pairs:
    if actionName in rs.actions:
      let input = reader(inputName).wrapInput()
      let actionExecuted = rs.actions[actionName].run(input)
      if recordingEnabled and actionExecuted:
        rs.recordActionAndFlushToFile RecordedAction[A](
          actionName: actionName, inputs: input, tickN: tickN
        )

proc recordFrameData*[A, T](
    rs: var ReplaySystem[A],
    setterName: A,
    tickN: uint64,
    data: T,
    recordingEnabled: bool,
) =
  if recordingEnabled:
    let input = wrapInput(data)
    rs.recordActionAndFlushToFile RecordedAction[A](
      actionName: setterName, inputs: input, tickN: tickN
    )

proc initReplayPlayer*[A](replayName: string, actions: Actions[A]): ReplaySystem[A] =
  let filename = A.getReplayFilename(replayName)
  result = ReplaySystem[A](Player(
    replayStream: newFileStream(filename, fmRead),
    actions: actions,
  ))
  doAssert not result.replayStream.isNil, fmt"Could not open replay file: {filename}"

proc play*[A](rs: var ReplaySystem[A], tickN: uint64): bool =
  case rs
  of Player(lastPlayedI):
    result = true
    var i = max(0, lastPlayedI + 1)
    while true:
      let newBufferNeeded =
        rs.buf == ReplayBuffer[A].default or
        tickN > rs.buf.data[replayBufSize - 1].tickN or
        (tickN == rs.buf.data[replayBufSize - 1].tickN and lastPlayedI >= rs.buf.data.high)
      if newBufferNeeded:
        if rs.replayStream.atEnd():
          return false
        let replayBufBytes = rs.replayStream.readStr(sizeof ReplayBuffer[A])
        rs.buf = replayBufBytes.fromFlatty(ReplayBuffer[A])
        i = 0
        lastPlayedI = -1

      let recordedAction = rs.buf.data[i]
      if recordedAction == RecordedAction[A].default:
        return false
      elif recordedAction.tickN > tickN:
        break
      elif recordedAction.tickN == tickN:
        discard rs.actions[recordedAction.actionName].run(recordedAction.inputs)

      lastPlayedI = i
      i += 1
  of InputOnly, Recorder:
    result = false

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
