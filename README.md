# FrameLimiter

A frame rate limiter for native macOS Metal games on Apple Silicon, including Intel-only games running through Rosetta. It injects as a dynamic library (`DYLD_INSERT_LIBRARIES`) to cap a game's frame rate to a configurable, live-tunable target, independent of VSync.

This is intended for fanless Apple Silicon laptops, where rendering frames beyond the display's refresh rate (or what the game needs) wastes battery and generates heat.

## How it works

The limiter hooks `-[CAMetalLayer nextDrawable]` (the core call games use to request framebuffers) and inserts a calculated delay using `mach_wait_until` to pace the render loop.

Unlike simple display presentation delays, delaying `nextDrawable` creates back-pressure in the render pipeline. This causes the game engine to stall naturally, lowering GPU utilization and saving power.

- **Zero busy-waiting**: It sleeps rather than spins to conserve energy.
- **Adaptive VSync**: If the target frame rate is set above the display refresh rate, the library turns off the layer's VSync (`displaySyncEnabled`) to minimize input latency (at the cost of screen tearing). At or below the refresh rate, the game's original VSync setting is respected.

When the game is moved to another Space or alt-tabbed, the limiter drops to `FRAME_LIMIT_BG_FPS` (default 10) and stops suppressing App Nap, then restores the foreground cap when you switch back.

## Download

Get `FrameLimiter.zip` from the [Releases](../../releases) page, unzip it, and move
`FrameLimiter.app` to `/Applications`. No Xcode tools are needed. Requires macOS 12 or later.

The app is ad-hoc signed, not notarized, so macOS blocks the first launch. Clear the
download quarantine once:

```bash
xattr -dr com.apple.quarantine /Applications/FrameLimiter.app
```

Or open it, then click **Open Anyway** in System Settings → Privacy & Security.

## Building

To build the library:

```bash
make build
```

This compiles:
- `build/frame_limiter.dylib` (universal `arm64` + `x86_64`, ad-hoc signed)
- `build/fl_wrapper` (universal game launcher wrapper, see below)
- `build/minimal_metal_app` (a test harness)
- `build/FrameLimiter.app` (menu-bar agent)

`make release` also zips the app to `build/FrameLimiter.zip` for a GitHub release.

## Usage

### Menu-bar app (recommended)

```bash
make build
make install-app        # build/FrameLimiter.app -> /Applications, registered with Launch Services
```

Open FrameLimiter from the menu bar (or Spotlight). Use the **Games** menu to install/uninstall the limiter on a game — Steam games are auto-detected, or **Add game…** for anything else. Then launch the game from Steam: the app opens on its own, shows the live fps, lets you change the cap / background cap / Metal HUD, and quits when the game exits.

- HUD and background-cap changes apply on the next launch.
- Re-run install after a game update. It's safe to re-run — it never touches the real game binary, and a failed install rolls back to a launchable state.

### CLI install (alternative)

`install-lsenv.sh` does the same install the Games menu does:

```bash
./scripts/install-lsenv.sh install "/path/to/Game.app" 80   # install (default 80 fps)
./scripts/install-lsenv.sh uninstall "/path/to/Game.app"    # revert to original
./scripts/install-lsenv.sh status "/path/to/Game.app"       # show state
./scripts/install-lsenv.sh cli                              # symlink flctl into ~/.local/bin
./scripts/install-lsenv.sh clean                            # remove the dylib + control files
```

It swaps the game's executable for a small prebuilt C wrapper (thinned to the game's CPU slices with `lipo`) that sets the env vars and execs the real binary (renamed `Executable.real`), copying the game's entitlements so Game Mode and the fullscreen path keep working. The dylib lives at `~/.framelimiter/frame_limiter.dylib` and the wrapper finds it there at launch, so moving or rebuilding the repo won't break installed games. `uninstall` reverts one bundle; `clean` removes the shared dylib and control files.

### Standalone (no Steam)

```bash
DYLD_INSERT_LIBRARIES=$PWD/build/frame_limiter.dylib \
FRAME_LIMIT_FILE=$HOME/.framelimiter.fps \
FRAME_LIMIT_FPS=80 \
"/path/to/Game.app/Contents/MacOS/Game"
```

### Standalone (Steam)

Open the game's **Properties** in your Steam Library. Under **General → Launch Options**, paste the following as one line. Replace `/path/to/FrameLimiter/build/frame_limiter.dylib` with the absolute path to your built library, then launch the game from Steam.

```sh
/bin/sh -c "open --env DYLD_INSERT_LIBRARIES=\"$STEAM_DYLD_INSERT_LIBRARIES:/path/to/FrameLimiter/build/frame_limiter.dylib\" --env FRAME_LIMIT_FILE=\"$HOME/.framelimiter.fps\" --env FRAME_LIMIT_FPS=80 -nW %command%"
```

Steam expands `%command%` to the game's `.app` bundle. `open --env` sets the variables for the game, and `$STEAM_DYLD_INSERT_LIBRARIES` keeps Steam's own libraries in the list. `-nW` opens a new instance and waits for it to exit. Keep the quoting as shown. [Launch option breakdown in ValveSoftware/steam-for-linux #5548](https://github.com/ValveSoftware/steam-for-linux/issues/5548#issuecomment-5160862808)

## Runtime tuning

The cap changes live, no restart. HUD and background-cap changes apply on the next launch. Change everything from the menu-bar app, or use `flctl` for hotkeys and scripting.

### flctl (hotkeys & scripting)

CLI front-end over the same `~/.framelimiter.*` control files. Bind it to a global hotkey to change the cap mid-game, or call it from scripts. Put it on PATH with `./scripts/install-lsenv.sh cli`, then:

```bash
flctl 30          # Cap to 30 fps (takes effect immediately, clamped to 1000)
flctl off         # Disable the cap (takes effect immediately)
flctl on          # Restore the last active cap (takes effect immediately)
flctl toggle      # Toggle the cap on/off (takes effect immediately)
flctl hud off     # Hide the Metal HUD overlay (requires game restart)
flctl hud on      # Show the Metal HUD overlay (requires game restart)
flctl hud         # Show current HUD status
flctl bgfps 10    # Cap to 10 fps when not visible (requires game restart)
flctl bgfps off   # Don't throttle when backgrounded
flctl bgfps       # Show current background fps cap
flctl status      # Show attach-aware status (whether a game is injected and live fps)
flctl -h          # Show help
```

Bind the verbs to system-wide shortcuts — e.g. in Hammerspoon:

```lua
local fl = "/Users/aatricks/Documents/Dev/FrameLimiter/scripts/flctl"
hs.hotkey.bind({"cmd","alt"}, "L", function() hs.execute(fl.." toggle", true) end)
hs.hotkey.bind({"cmd","alt"}, "[", function() hs.execute(fl.." 30", true) end)
hs.hotkey.bind({"cmd","alt"}, "]", function() hs.execute(fl.." 80", true) end)
```

### Control files
The limiter state is managed via the following control files. `flctl`, the menu-bar app, and the wrapper binary all interact with these:

| File | Description |
|---|---|
| `~/.framelimiter.fps` | Live FPS target (single integer; `0` = off). The dylib watches it (250 ms poll). This is a **persistent source of truth** across launches; the installer seeds it with the default ONLY if it does not already exist, so a prior `flctl off` is respected on the next launch. |
| `~/.framelimiter.fps.last` | Last non-zero cap (used by `flctl on` and `toggle`). |
| `~/.framelimiter.hud` | Metal HUD on/off (`1`/`0`); read by the launcher at startup, applies on the **next launch** only. |
| `~/.framelimiter.bgfps` | Background/occluded FPS cap; read at launch, applies on the **next launch**. |
| `~/.framelimiter.status` | **Read-only heartbeat** written ~1x/second by the dylib; contains key=value lines (`pid`, `target`, `fg_target`, `measured_fps`, `background`, `bg_fps`, `refresh`, `vsync_mode`, `ts`). A reader treats the limiter as live when `ts` is within ~3 s of now. |
| `~/.framelimiter.log` | Appended log output (tail it, or use: `log stream --predicate 'eventMessage CONTAINS "framelimiter"'`). |

## Recommended Targets (60Hz Displays)

On fixed 60Hz displays (like most fanless MacBooks):
- **Below 60 FPS**: Stick to integer divisors of 60 (**30, 20, or 15 fps**) to prevent judder. Frame rates like 40 or 45 will stutter because frames won't line up with the display's refresh cycles.
- **At 60 FPS**: Matches the display refresh while saving power.
- **Above 60 FPS (e.g. 80)**: Lowers input latency, but requires VSync to be disabled (handled automatically) which causes tearing.

## Environment Variables

Configure behavior by setting these before launching:

| Variable | Default | Description |
|---|---|---|
| `FRAME_LIMIT_FPS` | *unset* | Target FPS. Unset or `0` disables the limiter. |
| `FRAME_LIMIT_FILE` | `$HOME/.framelimiter.fps` | Control file to watch for runtime changes. |
| `FRAME_LIMIT_LOGFILE` | *unset* | Append the log to this file (the wrapper sets `~/.framelimiter.log`). |
| `FRAME_LIMIT_STATUS_FILE` | `$HOME/.framelimiter.status` | Path of the heartbeat/status file. |
| `FRAME_LIMIT_REFRESH` | *auto-detected* | Screen refresh rate (Hz) for VSync switching. Auto-detected from the main display when unset, and re-detected on display reconfiguration. Set it only to pin a value manually. |
| `FRAME_LIMIT_VSYNC` | `-1` | `-1` auto (default), `0` force VSync off, `1` force VSync on. |
| `FRAME_LIMIT_BG_FPS` | `10` | FPS cap applied while the game is occluded / on another Space / not the active app. `0` disables background throttling entirely. While backgrounded the limiter also releases its App Nap assertion so macOS can throttle the process. |
| `FRAME_LIMIT_LOG` | `0` | `1` to log periodic FPS; `2` for per-frame timing details. |
| `FRAME_LIMIT_SIGNALS` | `0` | Set `1` to enable `SIGUSR1`/`SIGUSR2` target stepping (+/- 5 fps). |
| `FRAME_LIMIT_QOS` | `1` | Forces user-interactive QoS on the render thread. |
| `FRAME_LIMIT_NONAP` | `1` | Disables macOS App Nap throttling for the game process. |
| `MTL_HUD_ENABLED` | `1` | macOS native Metal HUD overlay toggle. Set to `0` to hide it. |

## Code Signing & Hardened Runtime

If a game is signed with the **Hardened Runtime**, macOS strips `DYLD_INSERT_LIBRARIES` before
the game starts, so the limiter can never attach — the game just runs uncapped and nothing is
detected. Most notarized commercial games (Blizzard, Rockstar, Ubisoft, App Store titles) are
hardened; most Steam games are not.

The installer detects this and refuses instead of reporting a success that cannot work:

```
refuse: Game is signed with the hardened runtime, so macOS strips
DYLD_INSERT_LIBRARIES at launch — installing as-is would report success while
the game runs uncapped and no limiter is ever detected.
```

Injecting anyway requires re-signing the game's own binary ad-hoc with
`com.apple.security.cs.allow-dyld-environment-variables` and
`com.apple.security.cs.disable-library-validation`. That **replaces the developer's
signature**, so it is opt-in:

```bash
FRAMELIMITER_RESIGN=1 ./scripts/install-lsenv.sh install "/path/to/Game.app" 80
```

In the menu-bar app, ticking a hardened game raises a confirmation dialog that does the same
thing. Verifying/repairing the game files in Steam or Battle.net restores the original
signature. **Do not do this on a multiplayer game with anti-cheat** — see Compatibility below.

To inspect a target without installing:
```bash
./scripts/check-target.sh "/path/to/Game.app/Contents/MacOS/Game"
```

A binary with a `__RESTRICT` segment is refused outright: that flag cannot be lifted by
re-signing, so injection is impossible.

**Entitlements that ad-hoc signing cannot carry** (`keychain-access-groups`,
`com.apple.developer.*`, `com.apple.private.*`, the App Sandbox) are dropped rather than
copied: AMFI kills a process that claims them without a matching Team ID or provisioning
profile, so keeping them would stop the game from launching at all. Features they gated —
Game Center, keychain sharing, sandboxing — stop working.

`uninstall` puts the original binary back in the executable slot, but it cannot restore the
signature: once re-signed, the binary stays ad-hoc and those entitlements stay gone.
Verifying/repairing the game files in Steam or Battle.net is what brings the developer's
signature back.

## Games that launch another app

The limiter is injected into the executable of the bundle you install into. If that
executable is only a launcher that starts a *different* app bundle, the game itself never
inherits the injection.

StarCraft II is the common case: `StarCraft II.app` is the version switcher
(`com.blizzard.starcraft2switcher`), not the game — it starts a separate, per-build app
bundle that does the rendering, and that child does not inherit the injection.

List every bundle under the game's install folder with its identifier, and install into the
one that isn't the launcher:

```bash
find "/Applications/StarCraft II" -maxdepth 4 -name '*.app' \
  -exec /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' {}/Contents/Info.plist \; -print
```

To tell whether the limiter attached, launch the game and check:

```bash
flctl status                 # live target/measured fps while the game runs
cat ~/.framelimiter.log      # "[framelimiter] loaded target=…" is written on injection
```

- Log line present, no status → the dylib loaded but nothing rendered through `CAMetalLayer`.
- Log empty, game ran → the wrapper ran but injection was stripped (hardened runtime).
- Log empty, nothing at all → the wrapped executable is not the process that renders.

## Compatibility

- **CPU architecture**: Supports native Apple Silicon games and Intel-only `x86_64` games through Rosetta. The installer thins its launcher to the same architecture slices as the real game executable.
- **Hardened runtime**: Requires an opt-in ad-hoc re-sign of the game binary (see above). Games with a `__RESTRICT` segment cannot be injected at all.
- **Launcher bundles**: Install into the app that renders, not a switcher/launcher that starts another bundle (e.g. StarCraft II — see above).
- **Anti-Cheat**: Do not use on games with active anti-cheat (Easy Anti-Cheat, BattlEye, VAC). Dylib injection and re-signing will trigger bans.
- **Translation Layers**: Does not support games running via Wine, CrossOver, Whisky, or GPTK. Those render from translation-layer processes inside the runner's own signed bundle, not from the game's `.app`, so there is nothing here to wrap.
- **Metal Only**: Requires the game to render via `CAMetalLayer`. OpenGL games are not supported.

## Testing

Verify the limiter using the minimal test app:

```bash
# Architecture/install regression suite
make test

# Headless test capped at 30 fps
make run-minimal FPS=30

# Windowed test capped at 80 fps with logging
WINDOWED=1 FRAME_LIMIT_LOG=1 ./scripts/run-minimal.sh 80
```

Keep the test window active for accurate timing; macOS throttles background processes.

## License

MIT
