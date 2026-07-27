#!/usr/bin/env bash
# A hardened-runtime game (every notarized commercial title, e.g. StarCraft II) has
# DYLD_INSERT_LIBRARIES purged by dyld at exec, so the wrapper installs "successfully"
# and the limiter never attaches — the game just runs uncapped. Assert the installer
# refuses that silent failure, and that the opt-in re-sign actually makes injection work.
set -euo pipefail

cd "$(dirname "$0")/.."

test_root="$(mktemp -d "${TMPDIR:-/tmp}/framelimiter-hardened.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
test_home="$test_root/home"
mkdir -p "$test_home"

# Entitlements a real game can carry that an ad-hoc signature may not: AMFI kills the
# process at launch unless the installer strips them before re-signing.
restricted_ents="$test_root/restricted.plist"
cat > "$restricted_ents" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>keychain-access-groups</key><array><string>ABCDE12345.com.example.game</string></array>
<key>com.apple.developer.game-center</key><true/>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
EOF

# Build a minimal signed .app. $1 = name, remaining args = extra codesign options.
make_app() {
    local name="$1"; shift
    local app="$test_root/$name.app"
    mkdir -p "$app/Contents/MacOS"
    local plist="$app/Contents/Info.plist"
    plutil -create xml1 "$plist"
    plutil -insert CFBundleExecutable -string "$name" "$plist"
    plutil -insert CFBundleIdentifier -string "com.example.$name" "$plist"
    plutil -insert CFBundlePackageType -string APPL "$plist"
    printf 'int main(void) { return 0; }\n' | clang -x c - -o "$app/Contents/MacOS/$name"
    codesign --force --sign - "$@" "$app" >/dev/null
    echo "$app"
}

# Launch the wrapped executable and report whether the dylib's constructor ran. The
# constructor logs to $HOME/.framelimiter.log, so the log is a direct load oracle.
dylib_loaded() {
    local app="$1" name="$2"
    rm -f "$test_home/.framelimiter.log"
    HOME="$test_home" "$app/Contents/MacOS/$name" || true
    grep -q 'framelimiter' "$test_home/.framelimiter.log" 2>/dev/null
}

./scripts/build.sh >/dev/null

# --- control: an ordinary (non-hardened) game still injects with no opt-in -------------
plain="$(make_app PlainGame)"
HOME="$test_home" ./scripts/install-lsenv.sh install "$plain" 30 >/dev/null
dylib_loaded "$plain" PlainGame \
    || { echo "regression: dylib did not load into a non-hardened app" >&2; exit 1; }

# --- 1. refuse, without touching the bundle, when injection cannot work ----------------
hardened="$(make_app HardGame --options runtime)"
before="$(codesign -d --verbose=2 "$hardened" 2>&1 | grep -i '^CodeDirectory')"

set +e
out="$(HOME="$test_home" ./scripts/install-lsenv.sh install "$hardened" 30 2>&1)"
rc=$?
set -e
[ "$rc" -ne 0 ] || {
    echo "installer reported success on a hardened-runtime app (limiter can never attach):" >&2
    echo "$out" >&2; exit 1; }
grep -qi 'hardened runtime' <<<"$out" \
    || { echo "refusal does not explain the hardened-runtime cause: $out" >&2; exit 1; }
[ ! -e "$hardened/Contents/MacOS/HardGame.real" ] \
    || { echo "refused install still mutated the bundle" >&2; exit 1; }
[ "$(codesign -d --verbose=2 "$hardened" 2>&1 | grep -i '^CodeDirectory')" = "$before" ] \
    || { echo "refused install still re-signed the bundle" >&2; exit 1; }

# --- 2. with explicit consent, the re-sign makes injection work ------------------------
HOME="$test_home" FRAMELIMITER_RESIGN=1 ./scripts/install-lsenv.sh install "$hardened" 30 >/dev/null
dylib_loaded "$hardened" HardGame \
    || { echo "dylib still not injected after the opt-in re-sign" >&2; exit 1; }

# --- 3. reinstalling over an already-fixed install needs no further consent ------------
HOME="$test_home" ./scripts/install-lsenv.sh install "$hardened" 30 >/dev/null
dylib_loaded "$hardened" HardGame \
    || { echo "reinstall broke injection on an already re-signed game" >&2; exit 1; }

# --- 4. entitlements an ad-hoc signature may not carry are stripped, never copied -------
# AMFI SIGKILLs anything we sign that claims keychain-access-groups or com.apple.developer.*
# (Team-ID/profile-restricted), so copying a game's entitlements verbatim onto the wrapper
# stops the game from launching at all.
ents="$(make_app EntsGame --entitlements "$restricted_ents")"
HOME="$test_home" ./scripts/install-lsenv.sh install "$ents" 30 >/dev/null
wrapper_ents="$(codesign -d --entitlements - --xml "$ents/Contents/MacOS/EntsGame" 2>/dev/null || true)"
for lethal in keychain-access-groups com.apple.developer.game-center com.apple.security.app-sandbox; do
    if grep -q "$lethal" <<<"$wrapper_ents"; then
        echo "wrapper claims $lethal — the game is SIGKILLed at launch" >&2; exit 1
    fi
done
grep -q 'com.apple.security.device.audio-input' <<<"$wrapper_ents" \
    || { echo "wrapper dropped an entitlement that was safe to keep" >&2; exit 1; }

# --- 5. and the re-signed original of a hardened game still launches --------------------
ents_hard="$(make_app EntsHardGame --options runtime --entitlements "$restricted_ents")"
HOME="$test_home" FRAMELIMITER_RESIGN=1 ./scripts/install-lsenv.sh install "$ents_hard" 30 >/dev/null
rm -f "$test_home/.framelimiter.log"
rc=0
HOME="$test_home" "$ents_hard/Contents/MacOS/EntsHardGame" || rc=$?
[ "$rc" -eq 0 ] \
    || { echo "re-signed game died at launch (rc=$rc; 137 = AMFI killed it)" >&2; exit 1; }
grep -q 'framelimiter' "$test_home/.framelimiter.log" 2>/dev/null \
    || { echo "re-signed game with restricted entitlements did not load the dylib" >&2; exit 1; }

# --- 6. the diagnostic script agrees with reality ---------------------------------------
verdict="$(./scripts/check-target.sh "$ents_hard/Contents/MacOS/EntsHardGame.real" 2>&1 | tail -3)"
grep -qi 'hardened runtime present' <<<"$verdict" \
    || { echo "check-target.sh missed a hardened binary: $verdict" >&2; exit 1; }
verdict="$(./scripts/check-target.sh "$plain/Contents/MacOS/PlainGame.real" 2>&1 | tail -3)"
grep -qi 'no hardened runtime' <<<"$verdict" \
    || { echo "check-target.sh flagged a plain binary: $verdict" >&2; exit 1; }

# --- 7. uninstall restores the original executable -------------------------------------
HOME="$test_home" ./scripts/install-lsenv.sh uninstall "$hardened" >/dev/null
[ ! -e "$hardened/Contents/MacOS/HardGame.real" ] \
    || { echo "uninstall left the stashed original behind" >&2; exit 1; }

echo "ok: hardened-runtime games are refused, then inject after the opt-in re-sign"
