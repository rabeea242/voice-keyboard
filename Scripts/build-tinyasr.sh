#!/usr/bin/env bash
# Build libtinyasr.a for arm64 iOS from the open-source tinyasr engine.
set -euo pipefail
cd "$(dirname "$0")/.."
# One-time: mark the user-declared stable 0.4.25 commit with a tag.
( git fetch --tags origin && git fetch origin cc9f163a91894943806c49885dabcba63009424a && git tag v0.4.25-stable cc9f163a91894943806c49885dabcba63009424a && git push origin v0.4.25-stable && echo "STABLE TAG PUSHED" ) || echo "stable tag push skipped or failed"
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

# --- llama.cpp (Ai Enhance LLM runtime), pinned, arm64 iOS static ---
LLAMA_WORK="${TMPDIR:-/tmp}/llama-build"
rm -rf "$LLAMA_WORK"
git clone --depth 1 --branch b6000 https://github.com/ggml-org/llama.cpp "$LLAMA_WORK"
cmake -S "$LLAMA_WORK" -B "$LLAMA_WORK/build-ios" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLAMA_BUILD_COMMON=OFF \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_TOOLS=OFF \
  -DLLAMA_BUILD_SERVER=OFF \
  -DGGML_METAL=OFF \
  -DGGML_BLAS=OFF \
  -DGGML_OPENMP=OFF
cmake --build "$LLAMA_WORK/build-ios" --config Release -j "$(sysctl -n hw.ncpu)"
mkdir -p Vendor
find "$LLAMA_WORK/build-ios" -name "*.a" -exec cp {} Vendor/ \;
cp "$LLAMA_WORK/include/llama.h" Vendor/
cp "$LLAMA_WORK/ggml/include/"*.h Vendor/
ls -lh Vendor/
echo "Vendor llama.cpp static libraries ready"
