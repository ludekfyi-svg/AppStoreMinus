#!/usr/bin/env bash
set -euo pipefail

# Build the AppStoreMinus Rust static library for aarch64-apple-ios
# and generate the C header via cbindgen.

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

TARGET="aarch64-apple-ios"
OUT_DIR="${ROOT}/../AppStoreMinusBridge"
LIB_NAME="libappstore_minus.a"
HEADER_NAME="appstore_minus.h"

echo "==> Ensuring Rust target ${TARGET} is installed…"
rustup target add "${TARGET}" 2>/dev/null || true

echo "==> Building release staticlib…"
cargo build --release --target "${TARGET}"

mkdir -p "${OUT_DIR}/lib" "${OUT_DIR}/include"

cp "target/${TARGET}/release/${LIB_NAME}" "${OUT_DIR}/lib/"
echo "    → ${OUT_DIR}/lib/${LIB_NAME}"

echo "==> Generating C header with cbindgen…"
if ! command -v cbindgen >/dev/null 2>&1; then
  cargo install cbindgen --locked
fi
cbindgen --config cbindgen.toml --crate appstore_minus --output "${OUT_DIR}/include/${HEADER_NAME}"
echo "    → ${OUT_DIR}/include/${HEADER_NAME}"

echo "==> Done. Link ${OUT_DIR}/lib/${LIB_NAME} in Xcode and include the header."
