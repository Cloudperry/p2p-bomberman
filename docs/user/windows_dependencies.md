# Windows Build-Time and Runtime Dependencies

Windows-specific system dependencies for building and running the project, excluding Nimble-installed Nim packages.

- **`bomberman-matchmaker.exe` (Server):** Needs only the C toolchain at build time and built-in Windows system DLLs at runtime — runs headless with no graphics or C++ dependencies.
- **`bomberman-game.exe` (Client):** Additionally needs C++ (`imguin` / `rlImGui`) at build time and an OpenGL 3.3+ GPU driver at runtime (`naylib` / Raylib).

---

## 1. Compiler & Language Tooling

### Build-Time

| Dependency | Scope | Why |
|---|---|---|
| `git` | Both | Fetches Nimble Git-URL packages (`naylib`, `imguin`, `vmath`, `flatty`, `confutils`, `chronicles`). |
| MinGW-w64 C compiler (`gcc`) & linker (`ld`, `ar`) | Both | Compiles Nim C output and Raylib C sources. Included in standard Nim Windows distributions. |
| MinGW-w64 C++ compiler (`g++`) | Client | Compiles Dear ImGui (`imguin`) and `rlImGui`. Included alongside `gcc` in Nim's bundled MinGW-w64. |
| Windows SDK / MinGW import libraries (`ws2_32`, `opengl32`, `gdi32`, `winmm`, `imm32`, `shell32`, `user32`, `kernel32`) | Both / Client | Standard Win32 networking, windowing, audio/timer, IME, and OpenGL import libs; bundled with MinGW-w64. |

> **Compiler note:** MinGW-w64 (`gcc`/`g++`, Nim's default on Windows) is the supported toolchain. MSVC (`--cc:vcc`) is untested and `config.nims` / `imguin` currently target GCC/MinGW flags (including linking `-limm32` on non-MSVC Windows builds).

### Runtime

Verified against the built PE import tables (`objdump -p`): **no external MinGW runtime DLLs** (`libgcc`, `libstdc++`, `libwinpthread`) are required to distribute or run the binaries — only built-in Windows system DLLs:

| System DLL | Scope | Why |
|---|---|---|
| `KERNEL32.dll`, `msvcrt.dll` | Both | Core Windows OS and C runtime APIs. |
| `WS2_32.dll` (loaded dynamically by `std/winlean`) | Both | Winsock2 TCP and UDP networking. |
| `USER32.dll`, `GDI32.dll`, `WINMM.dll`, `SHELL32.dll` | Client | GLFW/Raylib windowing, input, high-resolution timers, and shell APIs. |
| `IMM32.dll` | Client | Dear ImGui Win32 IME text-input support. |
| `OPENGL32.dll` (loaded dynamically by GLFW/Raylib) | Client | OpenGL ICD loader for Raylib's OpenGL 3.3 renderer. |

---

## 2. Graphics & Networking Runtime Requirements

- **OpenGL 3.3+ GPU driver (Client only):** Stock Windows without an installed GPU driver only provides Microsoft's OpenGL 1.1 software fallback, which cannot run Raylib's OpenGL 3.3 backend. Any standard Intel, AMD, or NVIDIA driver (or GPU-accelerated VM driver) is sufficient.
- **Windows Defender Firewall (LAN / WAN play):** The first time `bomberman-matchmaker.exe` or `bomberman-game.exe` binds sockets on `0.0.0.0`, Windows Defender Firewall may prompt to allow network access. Localhost testing (`127.0.0.1`) works regardless, but LAN and WAN P2P/matchmaking require allowing inbound/outbound TCP and UDP traffic.
- **Audio:** Raylib's `miniaudio` backend uses built-in Windows audio APIs (`WASAPI` / `DirectSound` / `WinMM`) only if audio is initialized (not currently required).

---

## 3. Installing Prerequisites

If you don't already have Nim (>= 2.4.0), MinGW-w64, and Git installed:

1. **Install Git for Windows:**
   ```powershell
   winget install --id Git.Git -e
   ```
2. **Install Nim (>= 2.4.0) with MinGW-w64:**
   - Download the official Windows `.zip` or installer from [nim-lang.org](https://nim-lang.org/install_windows.html) (includes Nim, Nimble, and MinGW-w64 `gcc`/`g++` in `dist/mingw64`), or install via `choosenim` / `scoop`.
   - Ensure `nim`, `nimble`, `gcc`, `g++`, and `git` are all available on `PATH`.
3. **Build the project:**
   ```powershell
   nimble build
   ```
   Nimble will automatically fetch and compile all Nim package dependencies into `bin\bomberman-matchmaker.exe` and `bin\bomberman-game.exe`.
