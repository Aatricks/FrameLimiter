#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

test_root="$(mktemp -d "${TMPDIR:-/tmp}/framelimiter-test.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

test_home="$test_root/home"
test_app="$test_root/IntelGame.app"
mkdir -p "$test_home" "$test_app/Contents/MacOS"

plist="$test_app/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleExecutable -string IntelGame "$plist"
plutil -insert CFBundleIdentifier -string com.example.intel-game "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"

printf 'int main(void) { return 0; }\n' |
    clang -arch x86_64 -x c - -o "$test_app/Contents/MacOS/IntelGame"
codesign --force --sign - "$test_app" >/dev/null

./scripts/build.sh >/dev/null
if ! install_output="$(HOME="$test_home" ./scripts/install-lsenv.sh install "$test_app" 30 2>&1)"; then
    echo "$install_output" >&2
    exit 1
fi

archs="$(lipo -archs "$test_app/Contents/MacOS/IntelGame")"
case " $archs " in
  *" x86_64 "*) ;;
  *) echo "installed wrapper cannot launch as x86_64: $archs" >&2; exit 1 ;;
esac

echo "ok: installer preserves Intel launch compatibility"
