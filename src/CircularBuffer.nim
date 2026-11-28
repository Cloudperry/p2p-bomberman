## Fixed-capacity ring buffer with wrap-around indexing and chronological slice copies.

type
  CircularBuffer*[N: static int, T] = object
    data*: array[N, T]
    nextWriteI*: Natural = 0

proc clear*[N, T](b: var CircularBuffer[N, T]) =
  ## Resets all slots to their default values and rewinds the write cursor to 0.
  b.data = default(array[N, T])
  b.nextWriteI = 0

proc push*[N, T](b: var CircularBuffer[N, T], v: T) =
  ## Writes `v` at `nextWriteI` and advances the write cursor modulo `N`.
  b.data[b.nextWriteI] = v
  b.nextWriteI = (b.nextWriteI + 1) mod b.data.len

func wrapAroundI*[N, T](b: CircularBuffer[N, T], i: int): Natural =
  ## Wraps any signed index `i` into `0..<N`.
  result = ((i mod b.data.len) + b.data.len) mod b.data.len

func lastWrittenI*[N, T](b: CircularBuffer[N, T]): Natural =
  ## Returns the index of the most recently written slot.
  b.wrapAroundI(b.nextWriteI - 1)

func lastWritten*[N, T](b: CircularBuffer[N, T]): T =
  ## Returns the most recently written element.
  b.data[b.lastWrittenI]

iterator range*[N, T](
  b: CircularBuffer[N, T],
  iStart, iEnd: Natural,
): T =
  ## Yields elements inclusively from `iStart` through `iEnd`, wrapping around `N`.
  assert iStart <= b.data.high and iEnd <= b.data.high
  var i = iStart
  while true:
    yield b.data[i]
    if i == iEnd:
      break
    i = (i + 1) mod b.data.len

proc getOrderedCopy*[LS, T](
  b: CircularBuffer[LS, T],
  LD: static int,
): array[LD, T] =
  ## Copies the `LD` most recently written elements in chronological order (oldest -> newest).
  static:
    doAssert LD > 0 and LD <= LS, "Destination length LD must be in 1..LS"
  var i = 0
  for item in b.range(b.wrapAroundI(b.nextWriteI - LD), b.lastWrittenI):
    result[i] = item
    inc i

proc getOrderedCopy*[N, T](b: CircularBuffer[N, T]): array[N, T] =
  ## Copies all `N` elements in chronological order (oldest -> newest).
  b.getOrderedCopy(N)
