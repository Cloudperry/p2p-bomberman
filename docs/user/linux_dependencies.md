# Linux Build-Time and Runtime Dependencies

Linux-only system dependencies for building and running the project, excluding Nim itself and Nimble-installed packages.

- **`bomberman-matchmaker` (Server):** Needs only the C toolchain/runtime (`glibc`, `libm`) — runs headless with no graphics or C++ dependencies.
- **`bomberman-game` (Client):** Additionally needs C++ (`imguin` / `rlImGui`) and X11 + OpenGL 3.3 (`naylib` / Raylib).

---

## 1. Compiler & Language Tooling

### Build-Time

| Dependency | Scope | Why |
|---|---|---|
| `git` | Both | Fetches Nimble Git-URL packages. |
| C compiler (`gcc`/`clang`) & linker (`ld`, `ar`) | Both | Compiles Nim C output and Raylib C sources. |
| `glibc` dev headers (`libc`, `libm`, `pthread`, `dl`, `rt`) | Both | Standard Linux/POSIX C and socket headers. |
| C++ compiler (`g++`/`clang++`) & `libstdc++` dev | Client | Compiles Dear ImGui (`imguin`) and `rlImGui`. |

### Runtime

| Shared library | Scope | Why |
|---|---|---|
| `libc.so.6`, `libm.so.6`, `ld-linux-x86-64.so.2` | Both | Core Linux C runtime (`glibc`). |
| `libstdc++.so.6`, `libgcc_s.so.1` | Client | C++ runtime for Dear ImGui / `rlImGui`. |

---

## 2. Windowing & Graphics (Client Only)

### Build-Time

| Dependency | Link flags | Why |
|---|---|---|
| OpenGL dev headers (`libGL`) | `-lGL` | Raylib OpenGL 3.3 renderer. |
| X11 dev headers (`libX11`, `libXrandr`, `libXinerama`, `libXi`, `libXcursor`) | `-lX11 -lXrandr -lXinerama -lXi -lXcursor` | GLFW/Raylib windowing, monitors, and input. |

Optional non-default `naylib` backends:
- **Wayland (`-d:wayland`):** `wayland-scanner` + dev headers for `wayland-client`, `wayland-cursor`, `wayland-egl`, `xkbcommon`.
- **DRM/KMS (`-d:drm`):** `pkg-config` + dev headers for `libdrm`, `gbm`, `EGL`, `GLESv2`.

### Runtime

| Dependency | Libraries / Component | Why |
|---|---|---|
| OpenGL 3.3 loader & driver | `libGL.so.1` + GPU driver (Mesa / NVIDIA) or `llvmpipe` | 2D and ImGui rendering. |
| X11 runtime libraries | `libX11`, `libXrandr`, `libXinerama`, `libXi`, `libXcursor` (+ X11/XCB deps) | Windowing and input. |
| Display server | X11 (`Xorg`) or Wayland with XWayland (`DISPLAY`) | Required to open the client window. |

Optional runtime notes:
- **Audio:** Raylib's `miniaudio` loads ALSA / PulseAudio / PipeWire via `dlopen` only if audio is used (not required currently).
- **Headless testing:** `xvfb-run` + Mesa (`LIBGL_ALWAYS_SOFTWARE=1`).

---

## 3. Installing Packages by Distribution

### Debian / Ubuntu

**Build + runtime:**

```sh
sudo apt update
sudo apt install -y \
  git build-essential \
  libgl1-mesa-dev libglu1-mesa-dev \
  libx11-dev libxrandr-dev libxinerama-dev libxi-dev libxcursor-dev
```

**Runtime only (prebuilt client):**

```sh
sudo apt install -y \
  libstdc++6 libgl1 libglx-mesa0 \
  libx11-6 libxrandr2 libxinerama1 libxi6 libxcursor1
```

**Optional headless testing:** `sudo apt install -y xvfb libgl1-mesa-dri`

### Arch Linux

**Build + runtime (headers included):**

```sh
sudo pacman -S --needed \
  git base-devel \
  libglvnd mesa \
  libx11 libxrandr libxinerama libxi libxcursor
```

**Optional headless testing:** `sudo pacman -S --needed xorg-server-xvfb`

### Fedora

**Build + runtime:**

```sh
sudo dnf install -y \
  git gcc gcc-c++ \
  mesa-libGL-devel \
  libX11-devel libXrandr-devel libXinerama-devel libXi-devel libXcursor-devel
```

**Runtime only (prebuilt client):**

```sh
sudo dnf install -y \
  libstdc++ libglvnd-glx mesa-dri-drivers \
  libX11 libXrandr libXinerama libXi libXcursor
```

**Optional headless testing:** `sudo dnf install -y xorg-x11-server-Xvfb`
