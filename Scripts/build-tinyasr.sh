#!/usr/bin/env bash
# Build libtinyasr.a for arm64 iOS from the open-source tinyasr engine.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="${TMPDIR:-/tmp}/tinyasr-build"
rm -rf "$WORK"
git clone --depth 1 https://github.com/dkaraush/tinyasr.git "$WORK"
rustup target add aarch64-apple-ios
( cd "$WORK" && cargo build --release --features c-api --target aarch64-apple-ios )
mkdir -p Vendor
cp "$WORK/target/aarch64-apple-ios/release/libtinyasr.a" Vendor/
cp "$WORK/include/tinyasr.h" Vendor/
cp "$WORK/include/tinylid.h" Vendor/
echo "Vendor/libtinyasr.a ready"
