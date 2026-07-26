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
