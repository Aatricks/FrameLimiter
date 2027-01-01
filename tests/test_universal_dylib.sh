#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

./scripts/build.sh >/dev/null

archs="$(lipo -archs build/frame_limiter.dylib)"
case " $archs " in
  *" arm64 "*) ;;
  *) echo "missing arm64 slice: $archs" >&2; exit 1 ;;
esac
case " $archs " in
  *" x86_64 "*) ;;
  *) echo "missing x86_64 slice: $archs" >&2; exit 1 ;;
esac

echo "ok: frame_limiter.dylib supports arm64 and x86_64"

# Without an explicit target, clang stamps the build machine's own macOS version as the minimum.
for bin in build/frame_limiter.dylib build/fl_wrapper build/FrameLimiter.app/Contents/MacOS/FrameLimiter; do
  minos="$(vtool -show-build "$bin" | awk '$1 == "minos" { print $2 }' | sort -u)"
  [ "$minos" = "12.0" ] || { echo "$bin: minimum macOS is $minos, expected 12.0" >&2; exit 1; }
done

echo "ok: binaries run on macOS 12.0 and later"
