#!/usr/bin/env bash
# CI simulator smoke test: build for iOS Simulator, install, launch,
# screenshot main UI, verify app stays alive. Honest limits: simulator
# has no real mic, no WhatsApp/Telegram host, no sideload signing —
# it proves launch/UI/version, not dictation on Rabee's iPhone.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p smoke
echo "== Enhance acceptance tests (deterministic layer) ==" | tee smoke/report.txt
swiftc -o smoke/enhance-tests Shared/Enhance.swift Tests/enhance_acceptance.swift
./smoke/enhance-tests | tee -a smoke/report.txt

echo "== Build simulator static libs ==" | tee -a smoke/report.txt
export PATH="$HOME/.cargo/bin:$PATH"
WORK="${TMPDIR:-/tmp}/tinyasr-sim"
rm -rf "$WORK"; git clone --depth 1 https://github.com/dkaraush/tinyasr.git "$WORK"
rustup target add aarch64-apple-ios-sim
( cd "$WORK" && cargo build --release --features c-api --target aarch64-apple-ios-sim )
mkdir -p VendorSim
cp "$WORK/target/aarch64-apple-ios-sim/release/libtinyasr.a" VendorSim/
LLAMA_WORK="${TMPDIR:-/tmp}/llama-sim"
rm -rf "$LLAMA_WORK"
git clone --depth 1 --branch b6000 https://github.com/ggml-org/llama.cpp "$LLAMA_WORK"
cmake -S "$LLAMA_WORK" -B "$LLAMA_WORK/build-sim" \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphonesimulator \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_SERVER=OFF \
  -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_OPENMP=OFF
cmake --build "$LLAMA_WORK/build-sim" --config Release -j "$(sysctl -n hw.ncpu)"
find "$LLAMA_WORK/build-sim" -name "*.a" -exec cp {} VendorSim/ \;
ls VendorSim/ | tee -a smoke/report.txt

echo "== Build app for simulator ==" | tee -a smoke/report.txt
bash Scripts/download-models.sh
xcodegen generate
xcodebuild -project VoiceKeyboard.xcodeproj -scheme VoiceKeyboard \
  -configuration Release -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build-sim CODE_SIGNING_ALLOWED=NO \
  LIBRARY_SEARCH_PATHS='$(SRCROOT)/VendorSim' build | tail -5
APP=$(find build-sim -name "VoiceKeyboard.app" -type d | head -1)
echo "App: $APP" | tee -a smoke/report.txt
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist" | tee -a smoke/report.txt

echo "== Boot simulator, install, launch, screenshot ==" | tee -a smoke/report.txt
DEVICE=$(xcrun simctl list devices available | grep -E 'iPhone 1[6-9]' | head -1 | grep -oE '[0-9A-F-]{36}')
echo "Device: $DEVICE" | tee -a smoke/report.txt
xcrun simctl boot "$DEVICE" || true
xcrun simctl bootstatus "$DEVICE" -b
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl launch "$DEVICE" com.rabee.voicekeyboard | tee -a smoke/report.txt
sleep 6
xcrun simctl io "$DEVICE" screenshot smoke/main-ui.png
# App must still be running (no launch crash)
if xcrun simctl spawn "$DEVICE" launchctl list | grep -q voicekeyboard; then
  echo "PASS app alive after launch" | tee -a smoke/report.txt
else
  echo "FAIL app not running after launch (crash?)" | tee -a smoke/report.txt
  xcrun simctl spawn "$DEVICE" log show --last 2m --predicate 'process == "VoiceKeyboard"' >> smoke/report.txt || true
  exit 1
fi
echo "SMOKE PASS" | tee -a smoke/report.txt
