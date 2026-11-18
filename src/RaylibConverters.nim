## Implicit converters bridging Nim/vmath types with Raylib's C types.
##
## Allows using standard `int`, `float`, and `vmath` vectors without `'f32` or
## `'i32` literals across game and rendering code.

import pkg/[raylib, vmath]

type
  ColorTuple* = tuple[r, g, b: int] ## RGB color tuple with 0..255 components.

converter vec2ToRaylibVec*(v: vmath.Vec2): raylib.Vector2 {.inline.} =
  ## Converts a single-precision `vmath.Vec2` to Raylib's `Vector2`.
  raylib.Vector2(x: v.x, y: v.y)

converter dvec2ToRaylibVec*(v: vmath.DVec2): raylib.Vector2 {.inline.} =
  ## Converts a double-precision `vmath.DVec2` to Raylib's `Vector2`.
  raylib.Vector2(x: v.x.float32, y: v.y.float32)

converter raylibVecToVec2*(v: raylib.Vector2): vmath.Vec2 {.inline.} =
  ## Converts Raylib's `Vector2` to `vmath.Vec2`.
  vec2(v.x, v.y)

converter colorTupleToRaylibColor*(c: ColorTuple): raylib.Color {.inline.} =
  ## Converts an RGB tuple to an opaque Raylib `Color`.
  raylib.Color(r: c.r.uint8, g: c.g.uint8, b: c.b.uint8, a: 255'u8)

converter intToInt32*(n: int): int32 {.inline.} =
  ## Converts Nim `int` to C-compatible `int32` for Raylib calls.
  n.int32

converter floatToFloat32*(x: float): float32 {.inline.} =
  ## Converts Nim `float` (`float64`) to `float32` for Raylib calls.
  x.float32
