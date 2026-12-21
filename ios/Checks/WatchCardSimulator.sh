#!/bin/bash
# Runs only on a fresh isolated simulator. No accounts or external SIP targets.
set -euo pipefail
cd "$(dirname "$0")/.."
artifacts=${1:?Pass an absolute path to SourcePackages/artifacts/linphone-sdk-swift-ios}
runtime=${2:-com.apple.CoreSimulator.SimRuntime.iOS-27-0}
out=$(mktemp -d)
app="$out/FonadoWatchCardCheck.app"
frameworks="$app/Frameworks"
mkdir -p "$frameworks"
cp Checks/WatchCardTest-Info.plist "$app/Info.plist"
for dir in "$artifacts"/*/*.xcframework/ios-*-simulator/*.framework; do cp -R "$dir" "$frameworks/"; done
python3 - "$app/Tone.wav" <<'PY'
import sys, wave, struct, math
with wave.open(sys.argv[1], 'wb') as wav:
    wav.setparams((1,2,16000,0,'NONE','not compressed'))
    wav.writeframes(b''.join(struct.pack('<h', int(7000*math.sin(2*math.pi*400*i/16000))) for i in range(16000*6)))
PY
device=$(xcrun simctl create "Fonado Card Check $$" com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$runtime")
cleanup() {
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device"
    /bin/rm -rf -- "$out"
}
trap cleanup EXIT
xcrun simctl bootstatus "$device" -b
for suite in Driver Loopback; do
    xcrun --sdk iphonesimulator clang -target arm64-apple-ios17-simulator -I FonadoAI -F"$frameworks" \
      -framework linphone -framework mediastreamer2 -framework ortp -framework bctoolbox -framework Foundation \
      -Wl,-rpath,@executable_path/Frameworks -Wall FonadoAI/FonadoWatchCard.c "Checks/WatchCard$suite.m" -o "$app/FonadoWatchCardCheck"
    xcrun simctl install "$device" "$app"
    xcrun simctl launch --console "$device" ai.fonado.sim.cardvalidation.ios27.localonly 2>&1 | tee "$out/$suite.log"
    if grep -Fq 'CHECK FAILED' "$out/$suite.log"; then exit 1; fi
    if [[ "$suite" == Driver ]]; then grep -Fq 'TEST PASS: shutdown' "$out/$suite.log"
    else grep -Fq 'TEST PASS: original defaults retained after hangup' "$out/$suite.log"; fi
done
