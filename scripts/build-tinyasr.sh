#!/usr/bin/env bash
# Builds build/tinyasr/libtinyasr.dylib, the recognizer behind Live dictation (needs Rust: https://rustup.rs).
# The source is pinned to one commit, which must match TinyASRFiles.commit. Skipped when already built.
set -euo pipefail

COMMIT="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/tinyasr"

if [[ -f "$OUT/libtinyasr.dylib" && "$(cat "$OUT/commit" 2>/dev/null)" == "$COMMIT" ]]; then
  echo "→ TinyASR is up to date"
  exit 0
fi
command -v cargo >/dev/null || { echo "Live dictation needs Rust to build. Install it from https://rustup.rs" >&2; exit 1; }

echo "→ Building TinyASR (${COMMIT:0:7})"
mkdir -p "$OUT"
SRC="$(mktemp -d)"
trap 'rm -rf "$SRC"' EXIT
# Only the source: the repository also carries more than a gigabyte of models.
git clone --quiet --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git "$SRC"
git -C "$SRC" sparse-checkout set --no-cone /src/ /Cargo.toml /LICENSE
git -C "$SRC" checkout --quiet "$COMMIT"
(cd "$SRC" && MACOSX_DEPLOYMENT_TARGET=14.0 cargo rustc --quiet --release --features c-api --crate-type cdylib)
strip -x "$SRC/target/release/libtinyasr.dylib"
install_name_tool -id @rpath/libtinyasr.dylib "$SRC/target/release/libtinyasr.dylib"
cp "$SRC/target/release/libtinyasr.dylib" "$OUT/libtinyasr.dylib"
codesign --force --sign - "$OUT/libtinyasr.dylib"
cp "$SRC/LICENSE" "$OUT/LICENSE"
echo "$COMMIT" > "$OUT/commit"
