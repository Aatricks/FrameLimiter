# Design notes

## Goal

Cap a native Metal game's frame rate on a fanless Apple Silicon laptop to cut GPU
power/heat while keeping input latency low, independent of the game's VSync setting.
The cap must be configurable and tunable at runtime.

A frame limiter can only add waits — it caps downward and cannot raise a game above the
rate it already produces. An above-refresh target (e.g. 80 on a 60 Hz panel) therefore
only does anything when the game genuinely free-runs above refresh with VSync off.

## Hook point

The chosen interception point is **`-[CAMetalLayer nextDrawable]`**:

- `CAMetalLayer` is a public, concrete class, so it can be obtained by name
  (`objc_getClass("CAMetalLayer")`) and its method swizzled globally with
  `method_setImplementation` — no per-instance discovery needed.
- It sits on the critical path of every Metal present, regardless of whether the game
  uses `MTKView`, a hand-rolled renderer, or SDL2's Metal backend.
- Pacing here propagates back-pressure: holding the render loop drains the in-flight
  drawable pool, which stalls the GPU pipeline and reduces real work — not just display
  latency.

### Pacing vs. `presentDrawable:afterMinimumDuration:`

An alternative is to rewrite `presentDrawable:` to
`presentDrawable:afterMinimumDuration:`. That delegates pacing to CoreAnimation and is
jitter-free, **but** `afterMinimumDuration` is a *minimum frame duration rounded up to a
whole refresh interval*. On a 60 Hz panel it can never exceed 60 fps and collapses any
target in (30, 60) to 30 (`1/58 s = 17.24 ms` rounds up to two refreshes = 33.3 ms). It's
useful only for exact refresh divisors, and useless for an above-refresh target, so the
primary mechanism is direct `mach_wait_until` pacing, which handles arbitrary targets.

### Adaptive VSync

`displaySyncEnabled` is set per the current target on the primary layer:

- `target > refresh` → `displaySyncEnabled = NO`, so the engine can produce frames faster
  than the panel refreshes (tearing on a fixed panel — the cost of lower latency).
- `target ≤ refresh` → restore the layer's original `displaySyncEnabled`.

The change is applied inside a disabled-action `CATransaction`, only when it needs to flip.

### Clock and sleep

- Deadlines accumulate (`next = prev + period`) so there is no per-frame drift, but never
  build up debt: after a long stall the schedule resyncs to "now + period".
- The sleep is `mach_wait_until` — no busy-waiting, since burning a core to shave sub-ms
  jitter would defeat the power-saving purpose.
- The render thread is pinned to user-interactive QoS and a light App Nap assertion is
  held, so the OS doesn't coalesce the paced sleeps. (A foreground game is never napped
  anyway; this is a safety net, and both are configurable.)

### Primary-layer selection

If a game presents more than one `CAMetalLayer` per frame (e.g. a UI overlay), pacing each
independently would over-throttle. The layer with the highest `nextDrawable` call count is treated as the
"primary" and is the only one paced; others pass through untouched.

## Recon (the reason most Steam games need no re-signing)

On Apple Silicon all loaded code must be validly signed, so the injected dylib is ad-hoc
signed. Beyond that, `DYLD_INSERT_LIBRARIES` is honored unless the target is "restricted":
a hardened runtime without `allow-dyld-environment-variables`, library validation that
rejects foreign dylibs, a `__RESTRICT` segment, or setuid.

Inspecting the primary test target (a native arm64 Metal game) showed none of those:

| Property | Value | Consequence |
|---|---|---|
| Arch | `arm64` | native Metal |
| Linkage | `Metal`, `MetalKit`, `QuartzCore` (+ SDL2 for windowing) | presents via `CAMetalLayer` |
| Code signature flags | `0x2(adhoc)` — no `runtime` flag | **no hardened runtime** |
| Entitlements | `disable-library-validation`, `get-task-allow` | foreign dylibs load freely |
| `__RESTRICT` segment | absent | DYLD env vars are not stripped |

So injection works by replacing the executable with a compiled C wrapper and copying the original game's entitlements, ensuring **Game Mode** and fullscreen compositor bypass optimizations remain active. The rest of the bundle is largely untouched. However, game updates *can* revert this by overwriting the wrapper executable, so the install script must be re-run after a game update. The install script automatically detects this and avoids clobbering the real binary. `scripts/check-target.sh` reproduces the hardened runtime check for any target and prints a verdict.

### Hardened-runtime games

The table above is the easy case. A notarized game (StarCraft II and most non-Steam
commercial titles) is signed with `CS_RUNTIME`, and dyld then purges every `DYLD_*`
variable across the `execv` from the wrapper into the real binary — verified locally:
an ad-hoc binary signed `--options runtime` sees `getenv("DYLD_INSERT_LIBRARIES") == NULL`,
and the same binary re-signed with `allow-dyld-environment-variables` +
`disable-library-validation` loads the dylib normally.

Because the failure is silent — the game launches perfectly and simply runs uncapped —
the installer treats it as a preflight condition rather than a runtime surprise: it
inspects the binary that will actually be exec'd (`<exe>.real` on a reinstall), and
refuses with exit code 3 before touching the bundle unless `FRAMELIMITER_RESIGN=1`
grants consent. With consent it re-signs `.real` ad-hoc, keeping the hardened runtime but
adding both entitlements, then verifies the result before continuing. The consent gate
exists because that re-sign destroys the developer's signature on a file we do not own;
the menu-bar app maps exit 3 to a confirmation dialog.

`__RESTRICT` is refused outright — no signature change can lift it.

### Entitlements an ad-hoc signature may not claim

Both signing paths — the wrapper, and the re-signed original — inherit the game's
entitlements, and some of those are fatal to inherit. Apple restricts
`keychain-access-groups`, `com.apple.developer.*`, `com.apple.private.*` and the App
Sandbox to a real Team ID or provisioning profile; AMFI does not ignore an unauthorised
claim, it SIGKILLs the process (verified locally: `rc=137` at launch, `rc=133` for a kept
`app-sandbox`). Copying them verbatim therefore converts a limiter that fails to attach
into a game that will not start, so the installer strips exactly those keys and keeps the
rest. This applies to the wrapper independently of the hardened-runtime work: any game
with keychain sharing hit it before.

### Rosetta games

Some Metal games still ship only an `x86_64` executable and therefore run through
Rosetta on Apple Silicon. Rosetta cannot mix `arm64` and `x86_64` code in one process,
so an arm64-only injected dylib either prevents launch or is not loaded. FrameLimiter's
dylib contains both slices, and the installer compiles the launcher with the same
supported slices as the original game executable. Environment propagation still lets
a launcher hand off to a child rendering process; each compatible child can load the
same universal dylib.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Above-refresh target unreachable (engine refresh-gated) | Works only if the game free-runs >refresh with VSync off; otherwise the useful range is ≤ refresh. |
| Tearing above refresh on a fixed panel | Inherent and accepted; adaptive VSync keeps VSync on at/below refresh. |
| Non-divisor judder below refresh | Prefer 30/20/15; document the trade-off. |
| Multiple layers / overlays | Pace only the primary layer (by call count). |
| Timer coalescing under power management | User-interactive QoS + App Nap assertion on the render thread. |
| Forcing VSync off destabilising engine timing | Only `displaySyncEnabled` is touched; can be left alone via configuration. |
| Anti-cheat (EAC/BattlEye/VAC) | Single-player only; injection will be flagged in multiplayer. |
| Hardened/notarised targets | Install refuses (exit 3) before mutating the bundle; `FRAMELIMITER_RESIGN=1` (or the app's dialog) re-signs `.real` with the two entitlements. |
| Launcher bundles that start another app | Nothing to inject in the launcher; README documents targeting the rendering bundle (e.g. StarCraft II's inner `SC2.app`). |
