type
  CircularBuffer*[N: Natural, T] = object
    data*: array[N, T]
    nextWriteI*: Natural = 0

proc push*[N, T](b: var CircularBuffer[N, T], v: T) =
  b.data[b.nextWriteI] = v
  b.nextWriteI += 1
  b.nextWriteI = b.nextWriteI mod b.data.len

proc lastWrittenI*[N, T](b: CircularBuffer[N, T]): Natural = (b.nextWriteI + b.data.len - 1) mod b.data.len

iterator range*[N, T](b: CircularBuffer[N, T], iStart, iEnd: Natural): T =
  assert iStart <= b.data.high and iEnd <= b.data.high
  var i = iStart
  while true:
    yield b.data[i]
    if i == iEnd:
      break
    i += 1
    i = i mod b.data.len

proc getOrderedCopy*[N, T](b: CircularBuffer[N, T]): array[N, T] =
  var i = 0
  for item in b.range(b.nextWriteI, b.lastWrittenI):
    result[i] = item
    i.inc
