#!/bin/bash
# install-lsenv.sh — inject frame_limiter into a .app by swapping its executable for a
# tiny C wrapper that sets DYLD_INSERT_LIBRARIES + the FRAME_LIMIT_* vars and then
# execv's the real binary (renamed to <exe>.real). The wrapper is re-signed with the
# app's own entitlements and the bundle is re-sealed, so macOS Game Mode and the
# fullscreen direct-to-display path keep working — unlike a plain executable swap that
# changes the signing identity.
#
# The injected dylib is published to a stable path (~/.framelimiter/frame_limiter.dylib)
# and that path is baked into the wrapper, so moving, rebuilding, or deleting this repo
# does not silently orphan an already-installed game.
#
#   scripts/install-lsenv.sh install   "/path/Game.app" [FPS]   # install / refresh (safe to re-run)
#   scripts/install-lsenv.sh uninstall "/path/Game.app"         # revert this bundle to original
#   scripts/install-lsenv.sh status    "/path/Game.app"         # show install state
#   scripts/install-lsenv.sh cli                                # symlink flctl into ~/.local/bin
#   scripts/install-lsenv.sh clean                              # remove the shared dylib + control files
#
# Re-run 'install' after a game update. It detects (via a marker string) whether the
# on-disk binary is our wrapper or a fresh game binary and never clobbers the real one;
# if anything fails mid-install, a trap restores a launchable executable.
#
# Run install/uninstall with the game closed.
set -euo pipefail

MODE="${1:-}"

# Resolve the prebuilt wrapper, dylib, and flctl for BOTH layouts: the repo (this script
# in scripts/, binaries in ../build) and a self-contained app bundle (this script copied
# into Contents/Resources/ alongside the same files). flctl sits next to this script in
# both layouts.
SELF="$(cd "$(dirname "$0")" && pwd)"
FLCTL="$SELF/flctl"
if [ -f "$SELF/fl_wrapper" ]; then
  WRAPPER_BIN="$SELF/fl_wrapper";          DYLIB="$SELF/frame_limiter.dylib"
else
  WRAPPER_BIN="$SELF/../build/fl_wrapper"; DYLIB="$SELF/../build/frame_limiter.dylib"
fi
STABLE_HOME="$HOME/.framelimiter"
STABLE_DYLIB="$STABLE_HOME/frame_limiter.dylib"
STATE="$STABLE_HOME/backups"
CTRL="$HOME/.framelimiter.fps"
PB=/usr/libexec/PlistBuddy
LSREG=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
MARKER="FRAMELIMITER_WRAPPER_v1"

# Detect ANY FrameLimiter wrapper — current builds AND older pre-marker ones. Every
# wrapper references the ~/.framelimiter control files, so this lowercase token is a
# reliable cross-version signal; a real game binary won't contain it. Using only the
# explicit MARKER here was a destructive bug: an older markerless wrapper was misread as
# a real game binary, and its .real (the actual game) got moved/deleted.
is_wrapper() { grep -aiq 'framelimiter' "$1" 2>/dev/null; }

# dyld purges every DYLD_* variable at exec for a binary signed with the hardened runtime
# (CS_RUNTIME) unless it carries com.apple.security.cs.allow-dyld-environment-variables,
# and library validation then rejects our ad-hoc-signed dylib unless
# com.apple.security.cs.disable-library-validation is also present. Every notarized
# commercial game is hardened, so without this check the install reports success and the
# limiter silently never attaches — the game just runs uncapped.
DYLD_ENV_ENT="com.apple.security.cs.allow-dyld-environment-variables"
LIBVAL_ENT="com.apple.security.cs.disable-library-validation"

# Note: plain `grep -q` in these pipelines would exit on the first match, SIGPIPE the
# producer, and — under `set -o pipefail` — report the whole pipeline as failed. Let grep
# drain its input instead and discard the match.
has_hardened_runtime() {
  codesign -d --verbose=2 "$1" 2>&1 | grep -E 'flags=[^ ]*runtime' >/dev/null
}

# A __RESTRICT segment (or setuid) makes the binary restricted for good: re-signing cannot
# lift it, so injection is impossible for that executable.
is_restricted_binary() { otool -l "$1" 2>/dev/null | grep '__RESTRICT' >/dev/null; }

# Dump a binary's entitlements to $2 as a plist, creating an empty dict when it has none.
dump_entitlements() {
  codesign -d --entitlements - --xml "$1" > "$2" 2>/dev/null || true
  [ -s "$2" ] || plutil -create xml1 "$2"
}

ent_enabled() {   # $1 = entitlements plist, $2 = key
  [ "$("$PB" -c "Print :$2" "$1" 2>/dev/null)" = "true" ]
}

# Apple restricts some entitlements to a real Team ID / provisioning profile. An ad-hoc
# signature cannot claim them, and AMFI does not ignore them — it SIGKILLs the process at
# launch (a kept `app-sandbox` dies in sandbox init instead). Copying a game's entitlements
# verbatim onto anything we ad-hoc sign therefore turns "the limiter didn't attach" into
# "the game won't start", so drop those keys. What they gated (Game Center, keychain
# sharing, the App Sandbox) stops working; the game itself still launches.
sanitize_entitlements() {
  local plist="$1" key
  for key in $(grep -o '<key>[^<]*</key>' "$plist" 2>/dev/null | sed 's/<[^>]*>//g'); do
    case "$key" in
      keychain-access-groups|com.apple.developer.*|com.apple.private.*|com.apple.security.app-sandbox|com.apple.security.temporary-exception.*)
        "$PB" -c "Delete :$key" "$plist" >/dev/null 2>&1 || true
        ;;
    esac
  done
}

# Does this binary already honour DYLD injection of our ad-hoc dylib?
injection_allowed() {
  has_hardened_runtime "$1" || return 0
  local ent; ent="$(mktemp -t framelimiter.probe)"
  dump_entitlements "$1" "$ent"
  local ok=1
  ent_enabled "$ent" "$DYLD_ENV_ENT" && ent_enabled "$ent" "$LIBVAL_ENT" && ok=0
  rm -f "$ent"
  return "$ok"
}

# ---- modes that take no app bundle ----
case "$MODE" in
  cli)
    mkdir -p "$HOME/.local/bin"
    ln -sf "$FLCTL" "$HOME/.local/bin/flctl"
    echo "linked flctl -> $HOME/.local/bin/flctl"
    case ":$PATH:" in
      *":$HOME/.local/bin:"*) ;;
      *) echo "note: add ~/.local/bin to your PATH to call 'flctl' directly";;
    esac
    exit 0
    ;;
  clean)
    rm -f "$CTRL" "$CTRL.last" \
          "$HOME/.framelimiter.hud" "$HOME/.framelimiter.bgfps" \
          "$HOME/.framelimiter.status" "$HOME/.framelimiter.log"
    rm -f "$HOME"/.framelimiter.status.tmp.* 2>/dev/null || true
    rm -f "$STABLE_DYLIB"
    rm -f "$HOME/.local/bin/flctl" 2>/dev/null || true
    echo "removed the shared dylib, control files, and the flctl symlink"
    echo "note: 'uninstall' any still-wrapped game bundles first"
    exit 0
    ;;
esac

# ---- modes that operate on an app bundle ----
APP="${2:-}"; FPS="${3:-80}"
[ -n "$MODE" ] && [ -n "$APP" ] || {
  echo "usage: $0 install|uninstall|status \"/path/Game.app\" [fps] | cli | clean"; exit 2; }
[ -d "$APP" ] || { echo "no such app bundle: $APP"; exit 1; }

PLIST="$APP/Contents/Info.plist"
EXE_NAME=$("$PB" -c "Print :CFBundleExecutable" "$PLIST")
EXE_PATH="$APP/Contents/MacOS/$EXE_NAME"
REAL_PATH="${EXE_PATH}.real"

resign() {
  # Preserve the game's entitlements (disable-library-validation, get-task-allow) and
  # re-seal the bundle. No --deep: nested dylibs keep their own signatures.
  codesign --force --sign - --preserve-metadata=entitlements,flags "$APP"
}

case "$MODE" in
  install)
    [ -f "$DYLIB" ] || { echo "dylib missing — run 'make build' first: $DYLIB"; exit 1; }
    [ -f "$WRAPPER_BIN" ] || { echo "wrapper missing — run 'make build' first: $WRAPPER_BIN"; exit 1; }

    # Refuse bundles whose executable isn't a Mach-O binary, BEFORE mutating anything.
    # DYLD_INSERT_LIBRARIES only applies to Mach-O executables, and codesign cannot seal a
    # renamed shell script as <exe>.real. This is the Steam launcher-shim case:
    # CFBundleExecutable is a run.sh that just does `open steam://run/<id>`, so the game is
    # launched by the Steam process and never inherits our injected env — there is nothing
    # to wrap here. An already-installed wrapper is itself Mach-O, so reinstalls still pass.
    if ! is_wrapper "$EXE_PATH" && ! file "$EXE_PATH" 2>/dev/null | grep -q 'Mach-O'; then
      echo "refuse: $EXE_NAME is not a Mach-O binary — this looks like a Steam launcher"
      echo "shim that hands off to Steam, so there is nothing to inject in this bundle."
      echo "Install into the real game .app instead — e.g. the one under"
      echo "~/Library/Application Support/Steam/steamapps/common/<game>/."
      exit 1
    fi

    # Whether injection can work at all is a property of the binary we will exec — on a
    # reinstall that is the stashed original, not the wrapper sitting in the exe slot.
    if is_wrapper "$EXE_PATH" && [ -f "$REAL_PATH" ]; then
      INJECT_TARGET="$REAL_PATH"
    else
      INJECT_TARGET="$EXE_PATH"
    fi

    if is_restricted_binary "$INJECT_TARGET"; then
      echo "refuse: $EXE_NAME is a restricted binary (__RESTRICT segment) — macOS strips"
      echo "DYLD_INSERT_LIBRARIES from it and re-signing cannot lift that, so the limiter"
      echo "could never attach. Nothing was changed."
      exit 1
    fi

    NEEDS_RESIGN=0
    injection_allowed "$INJECT_TARGET" || NEEDS_RESIGN=1
    if [ "$NEEDS_RESIGN" -eq 1 ] && [ "${FRAMELIMITER_RESIGN:-0}" != "1" ]; then
      echo "refuse: $EXE_NAME is signed with the hardened runtime, so macOS strips"
      echo "DYLD_INSERT_LIBRARIES at launch — installing as-is would report success while"
      echo "the game runs uncapped and no limiter is ever detected."
      echo
      echo "Injecting requires re-signing the game binary ad-hoc with"
      echo "  $DYLD_ENV_ENT"
      echo "  $LIBVAL_ENT"
      echo "which REPLACES the developer's signature on:"
      echo "  $INJECT_TARGET"
      echo "'uninstall' will not undo that — only verifying/repairing the game files in"
      echo "Steam or Battle.net restores the developer's signature."
      echo "Do not do this for a multiplayer game with anti-cheat unless you accept the risk."
      echo
      echo "To proceed:  FRAMELIMITER_RESIGN=1 $0 install \"$APP\" $FPS"
      echo "Nothing was changed."
      exit 3
    fi

    MOVED_REAL=0
    WROTE_WRAPPER=0
    rollback() {
      rc=$?
      [ "$rc" -eq 0 ] && return
      if [ "$MOVED_REAL" -eq 1 ] && [ -f "$REAL_PATH" ]; then
        # We stashed the original this run — put it back so the bundle is launchable.
        rm -f "$EXE_PATH"; mv -f "$REAL_PATH" "$EXE_PATH"
        codesign --force --sign - --preserve-metadata=entitlements,flags "$APP" 2>/dev/null || true
        echo "install failed (rc=$rc) — restored the original executable" >&2
      elif [ "$WROTE_WRAPPER" -eq 1 ] && [ -f "$REAL_PATH" ]; then
        # Reinstall path: a recompile failed over an existing install. Fall back to the
        # plain original so the game still launches (uncapped); user can reinstall.
        rm -f "$EXE_PATH"; cp -p "$REAL_PATH" "$EXE_PATH"
        codesign --force --sign - --preserve-metadata=entitlements,flags "$APP" 2>/dev/null || true
        echo "install failed (rc=$rc) — left the original executable in place (uncapped)" >&2
      fi
    }
    trap rollback EXIT

    mkdir -p "$STABLE_HOME" "$STATE"

    # Publish the dylib to a stable, repo-independent location (shared by every installed
    # game; refreshed on each install).
    cp -f "$DYLIB" "$STABLE_DYLIB"
    codesign --force --sign - "$STABLE_DYLIB"

    # Legacy cleanup: older versions added an LSEnvironment dict. Remove it if present,
    # backing up the plist once so uninstall can restore it.
    if "$PB" -c "Print :LSEnvironment" "$PLIST" >/dev/null 2>&1; then
      BACKUP="$STATE/$(basename "$APP").Info.plist.bak"
      [ -f "$BACKUP" ] || cp -p "$PLIST" "$BACKUP"
      "$PB" -c "Delete :LSEnvironment" "$PLIST" 2>/dev/null || true
    fi

    if is_wrapper "$EXE_PATH"; then
      # Already our wrapper: the real binary is preserved at .real. Just refresh below.
      [ -f "$REAL_PATH" ] || {
        echo "ERROR: wrapper present but $REAL_PATH missing — corrupt install."
        echo "Reinstall the game from Steam, then run install again."; exit 1; }
    else
      # A genuine game binary: a fresh install, OR a post-update binary that replaced our
      # wrapper. It is authoritative → stash it as .real, overwriting any stale .real.
      mv -f "$EXE_PATH" "$REAL_PATH"
      MOVED_REAL=1
    fi

    # Consent given for a hardened-runtime game: keep the hardened runtime, but add the two
    # entitlements dyld and library validation check, so our env vars survive the execv into
    # the real binary and the ad-hoc-signed dylib is allowed to load. This replaces the
    # developer's signature on .real; the refusal above is where the user agreed to that.
    if [ "$NEEDS_RESIGN" -eq 1 ]; then
      ENT_REAL="$(mktemp -t framelimiter.real.entitlements)"
      dump_entitlements "$REAL_PATH" "$ENT_REAL"
      sanitize_entitlements "$ENT_REAL"
      for key in "$DYLD_ENV_ENT" "$LIBVAL_ENT"; do
        "$PB" -c "Add :$key bool true" "$ENT_REAL" 2>/dev/null \
          || "$PB" -c "Set :$key true" "$ENT_REAL"
      done
      codesign --force --sign - --options runtime --entitlements "$ENT_REAL" "$REAL_PATH"
      rm -f "$ENT_REAL"
      injection_allowed "$REAL_PATH" \
        || { echo "ERROR: re-signing $EXE_NAME did not enable DYLD injection"; exit 1; }
      echo "re-signed $EXE_NAME (ad-hoc, +DYLD entitlements) — developer signature replaced"
    fi

    # Match the real game's supported CPU slices. In particular, Intel-only Metal games
    # must launch through an x86_64 wrapper under Rosetta so the whole handoff stays in
    # the architecture that the bundle declares and the universal limiter can inject.
    WRAPPER_ARCHS=()
    for arch in $(lipo -archs "$REAL_PATH"); do
      case "$arch" in
        arm64|x86_64) WRAPPER_ARCHS+=("$arch") ;;
      esac
    done
    [ "${#WRAPPER_ARCHS[@]}" -gt 0 ] || {
      echo "ERROR: unsupported executable architecture: $(lipo -archs "$REAL_PATH" 2>/dev/null || echo unknown)"
      exit 1
    }

    # Put the prebuilt universal wrapper in the executable slot, thinned to the game's
    # slices. It finds the dylib under $HOME at launch, so nothing is compiled here.
    rm -f "$EXE_PATH"
    if [ "${#WRAPPER_ARCHS[@]}" -eq 1 ]; then
      lipo "$WRAPPER_BIN" -thin "${WRAPPER_ARCHS[0]}" -output "$EXE_PATH"
    else
      cp "$WRAPPER_BIN" "$EXE_PATH"
    fi
    chmod 755 "$EXE_PATH"
    WROTE_WRAPPER=1

    # Replicate the real binary's entitlements onto the wrapper — minus the ones an ad-hoc
    # signature cannot carry, which would get the wrapper killed the moment the game is
    # launched — then re-seal the bundle.
    ENT="$(mktemp -t framelimiter.entitlements)"
    if codesign -d --entitlements - --xml "$REAL_PATH" > "$ENT" 2>/dev/null && [ -s "$ENT" ]; then
      sanitize_entitlements "$ENT"
      codesign --force --sign - --entitlements "$ENT" "$EXE_PATH"
    else
      codesign --force --sign - "$EXE_PATH"
    fi
    rm -f "$ENT"

    resign
    "$LSREG" -f "$APP" 2>/dev/null || true

    codesign --verify --ignore-resources "$APP" 2>/dev/null \
      || { echo "WARNING: main signature failed to verify"; exit 1; }
    echo "signature OK (wrapper + bundle sealed)"

    # Seed the live control file with the default ONLY if absent, so the file remains the
    # persistent source of truth across launches (a prior 'flctl off' is not clobbered).
    [ -f "$CTRL" ] || echo "$FPS" > "$CTRL"

    trap - EXIT
    echo "installed: wrapper compiled (target ${FPS} fps, dylib ${STABLE_DYLIB}). Launch normally from Steam."
    ;;

  uninstall)
    if is_wrapper "$EXE_PATH" && [ -f "$REAL_PATH" ]; then
      rm -f "$EXE_PATH"; mv -f "$REAL_PATH" "$EXE_PATH"
      echo "restored original executable"
    elif [ -f "$REAL_PATH" ]; then
      # The current exe is not our wrapper (e.g. a game update replaced it). Keep it and
      # just drop the now-stale stash.
      rm -f "$REAL_PATH"
      echo "current executable is not the wrapper; removed stale ${EXE_NAME}.real"
    else
      echo "not installed (no wrapper, no .real)"
    fi
    BACKUP="$STATE/$(basename "$APP").Info.plist.bak"
    if [ -f "$BACKUP" ]; then
      cp -p "$BACKUP" "$PLIST"; rm -f "$BACKUP"
      echo "restored original Info.plist"
    fi
    resign
    "$LSREG" -f "$APP" 2>/dev/null || true
    echo "note: control files and the shared dylib remain; run '$0 clean' to remove them"
    ;;

  status)
    if is_wrapper "$EXE_PATH"; then
      echo "installed (wrapper present)"
      [ -f "$REAL_PATH" ] && echo "  original: $REAL_PATH" \
                          || echo "  WARNING: $REAL_PATH missing (corrupt install)"
      [ -f "$STABLE_DYLIB" ] && echo "  dylib: $STABLE_DYLIB" \
                             || echo "  WARNING: $STABLE_DYLIB missing (game will run uncapped)"
    else
      echo "not installed"
    fi
    codesign -dv "$APP" 2>&1 | grep -E 'Signature|flags' || true
    ;;

  *) echo "unknown mode: $MODE"; exit 2;;
esac
