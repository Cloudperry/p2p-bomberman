## Compact `flatty` serialization overrides.
##
## Upstream `flatty` already serializes `bool` and `char` as 1 byte, but encodes
## every `enum` (including Nim 2.4 sum-type discriminators) as an 8-byte `int64`.
## Importing this module instead of `pkg/flatty` (and re-exporting `toFlatty` /
## `fromFlatty` from generic serialization helpers) encodes enums using the
## smallest fixed-width integer that fits `low(T)..high(T)` — 1 byte for
## standard enums up to 256 values — while preserving `FlattyError` validation
## for out-of-range ordinals and holes.

import std/macros
import pkg/flatty
import pkg/flatty/binny

export flatty

type VarUInt64* = distinct uint64 ## An unsigned 64-bit integer encoded as a base-128 varint.

proc toFlatty*(s: var string, x: VarUInt64) =
  var value = uint64(x)
  while value >= 0x80:
    s.addUint8(uint8(value and 0x7f) or 0x80)
    value = value shr 7
  s.addUint8(uint8(value))

proc fromFlatty*(s: string, i: var int, x: var VarUInt64) =
  var value = 0'u64
  for shift in countup(0, 63, 7):
    if i >= s.len:
      raise newException(FlattyError, "flatty: truncated uint64 varint")
    let octet = s.readUint8(i)
    inc i
    if shift == 63 and octet > 1:
      raise newException(FlattyError, "flatty: uint64 varint overflow")
    value = value or (uint64(octet and 0x7f) shl shift)
    if octet < 0x80:
      x = VarUInt64(value)
      return

macro compactEnumOrds(T: typedesc[enum]): untyped =
  ## Returns the defined ordinals of holey enum `T` as a compile-time `array[N, int64]`.
  result = nnkBracket.newTree()
  let impl = getTypeImpl(T.getType[1])
  for c in impl:
    if c.kind == nnkSym:
      result.add newCall(bindSym"int64", newCall(bindSym"ord", c))

template writeCompactEnum[T: enum](s: var string, x: T) =
  when low(T).int64 >= 0 and high(T).int64 <= high(uint8).int64:
    s.addUint8(x.ord.uint8)
  elif low(T).int64 >= low(int8).int64 and high(T).int64 <= high(int8).int64:
    s.addInt8(x.ord.int8)
  elif low(T).int64 >= 0 and high(T).int64 <= high(uint16).int64:
    s.addUint16(x.ord.uint16)
  elif low(T).int64 >= low(int16).int64 and high(T).int64 <= high(int16).int64:
    s.addInt16(x.ord.int16)
  elif low(T).int64 >= 0 and high(T).int64 <= high(uint32).int64:
    s.addUint32(x.ord.uint32)
  elif low(T).int64 >= low(int32).int64 and high(T).int64 <= high(int32).int64:
    s.addInt32(x.ord.int32)
  else:
    s.addInt64(x.ord.int64)

template readCompactEnumRaw[T: enum](s: string, i: var int): int64 =
  when low(T).int64 >= 0 and high(T).int64 <= high(uint8).int64:
    let v = s.readUint8(i).int64
    i += 1
    v
  elif low(T).int64 >= low(int8).int64 and high(T).int64 <= high(int8).int64:
    let v = s.readInt8(i).int64
    i += 1
    v
  elif low(T).int64 >= 0 and high(T).int64 <= high(uint16).int64:
    let v = s.readUint16(i).int64
    i += 2
    v
  elif low(T).int64 >= low(int16).int64 and high(T).int64 <= high(int16).int64:
    let v = s.readInt16(i).int64
    i += 2
    v
  elif low(T).int64 >= 0 and high(T).int64 <= high(uint32).int64:
    let v = s.readUint32(i).int64
    i += 4
    v
  elif low(T).int64 >= low(int32).int64 and high(T).int64 <= high(int32).int64:
    let v = s.readInt32(i).int64
    i += 4
    v
  else:
    let v = s.readInt64(i)
    i += 8
    v

# The `Ordinal` / `not Ordinal` split makes these constraints strictly more
# specific than upstream `flatty`'s `[T: enum and not range]`, so Nim picks
# them cleanly inside `flatty`'s own generic `object`/`seq`/`Table` routines
# without ambiguous-call errors.

proc toFlatty*[T: enum and Ordinal and not range](s: var string, x: T) =
  ## Serializes a contiguous enum using the smallest integer width that fits `T`.
  s.writeCompactEnum(x)

proc fromFlatty*[T: enum and Ordinal and not range](s: string, i: var int, x: var T) =
  ## Deserializes a contiguous enum and raises `FlattyError` if out of range.
  let value = readCompactEnumRaw[T](s, i)
  if value < low(T).int64 or value > high(T).int64:
    raise newException(
      FlattyError,
      "flatty: enum value " & $value & " out of range for " & $T,
    )
  x = cast[T](value)

proc toFlatty*[T: enum and not Ordinal and not range](s: var string, x: T) =
  ## Serializes a holey enum using the smallest integer width that fits `T`.
  s.writeCompactEnum(x)

proc fromFlatty*[T: enum and not Ordinal and not range](s: string, i: var int, x: var T) =
  ## Deserializes a holey enum and raises `FlattyError` if the ordinal is undefined.
  let value = readCompactEnumRaw[T](s, i)
  const ords = compactEnumOrds(T)
  var ok = false
  for o in ords:
    if o == value:
      ok = true
      break
  if not ok:
    raise newException(
      FlattyError,
      "flatty: enum value " & $value & " out of range for " & $T,
    )
  x = cast[T](value)
