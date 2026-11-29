## Thin Nim wrapper around `rlImGui` bridging `naylib` (Raylib) and `imguin` (Dear ImGui).
##
## Compiles the unmodified `src/external/rlImGui` Git submodule (`raylib-extras/rlImGui`,
## ZLIB license) against the Raylib and Dear ImGui include paths registered by
## `pkg/raylib` and `pkg/imguin/cimgui`.

import std/[os, strutils]
import pkg/raylib except Vec2, Vec3, Vec4, Ivec2, Ivec3, Ivec4
import pkg/imguin/cimgui

proc currentSourceDir(): string {.compileTime.} =
  result = currentSourcePath().replace("\\", "/")
  result = result[0 ..< result.rfind("/")]

const
  rlimguiPath = joinPath(currentSourceDir(), "rlImGui").replace("\\", "/")
  rlimguiCppPath = joinPath(rlimguiPath, "rlImGui.cpp").replace("\\", "/")

when not fileExists(rlimguiCppPath):
  {.error: "Missing `src/external/rlImGui/rlImGui.cpp`. Initialize Git submodules with: git submodule update --init --recursive".}

{.passC: "-I" & quoteShell(rlimguiPath).}
{.passC: "-DNO_FONT_AWESOME".}
# `naylib` renames `Rectangle` and `ShowCursor` in its bundled `raylib.h` to avoid Win32 API collisions.
{.passC: "-DRectangle=rlRectangle -DShowCursor=rlShowCursor".}
{.compile: rlimguiCppPath.}

proc rlImGuiSetup*(darkTheme: bool) {.cdecl, importc: "rlImGuiSetup".}
  ## Initializes the `rlImGui` backend and Dear ImGui context on top of the active Raylib window.

proc rlImGuiBegin*() {.cdecl, importc: "rlImGuiBegin".}
  ## Starts a new Dear ImGui frame and processes Raylib input events.

proc rlImGuiBeginDelta*(deltaTime: cfloat) {.cdecl, importc: "rlImGuiBeginDelta".}
  ## Starts a new Dear ImGui frame with an explicit `deltaTime`.

proc rlImGuiEnd*() {.cdecl, importc: "rlImGuiEnd".}
  ## Finalizes the current Dear ImGui frame and renders it via Raylib's `rlgl`.

proc rlImGuiShutdown*() {.cdecl, importc: "rlImGuiShutdown".}
  ## Shuts down `rlImGui` and releases the Dear ImGui context and font textures.

proc rlImGuiBeginInitImGui*() {.cdecl, importc: "rlImGuiBeginInitImGui".}
  ## Begins custom `rlImGui` initialization.

proc rlImGuiEndInitImGui*() {.cdecl, importc: "rlImGuiEndInitImGui".}
  ## Completes custom `rlImGui` initialization.

proc rlImGuiImage*(image: ptr Texture) {.cdecl, importc: "rlImGuiImage".}
proc rlImGuiImageSize*(image: ptr Texture; width, height: cint) {.cdecl, importc: "rlImGuiImageSize".}
proc rlImGuiImageSizeV*(image: ptr Texture; size: Vector2) {.cdecl, importc: "rlImGuiImageSizeV".}
proc rlImGuiImageRect*(image: ptr Texture; destWidth, destHeight: cint; sourceRect: Rectangle) {.cdecl, importc: "rlImGuiImageRect".}
proc rlImGuiImageRenderTexture*(image: ptr RenderTexture) {.cdecl, importc: "rlImGuiImageRenderTexture".}
proc rlImGuiImageRenderTextureFit*(image: ptr RenderTexture; center: bool) {.cdecl, importc: "rlImGuiImageRenderTextureFit".}
proc rlImGuiImageButton*(name: cstring; image: ptr Texture): bool {.cdecl, importc: "rlImGuiImageButton".}
proc rlImGuiImageButtonSize*(name: cstring; image: ptr Texture; size: Vector2): bool {.cdecl, importc: "rlImGuiImageButtonSize".}
