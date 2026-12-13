#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> [1/4] Testing & building Layer 2 Rust engine..."
cargo test --manifest-path "$ROOT_DIR/engine/Cargo.toml"
cargo build --release --manifest-path "$ROOT_DIR/engine/Cargo.toml"

echo "==> [2/4] Building macOS Swift packages (HAL + Bridge + App)..."
(cd "$ROOT_DIR/macos" && swift build)

echo "==> [3/4] Running Swift HAL & Bridge integration verification..."
"$ROOT_DIR/macos/.build/debug/FilmScannerVerify"

echo "==> [4/4] Done! Run the macOS app with:"
echo "    $ROOT_DIR/macos/.build/debug/FilmScannerApp"
