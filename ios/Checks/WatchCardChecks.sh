#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
artifacts=${1:?Pass the path to SourcePackages/artifacts/linphone-sdk-swift-ios}
flags=()
for f in "$artifacts"/*/*.xcframework/ios-arm64; do flags+=("-F$f"); done
out=$(mktemp -d)
trap 'rm -f "$out/WatchCardChecks" "$out/WatchCard.o"; rmdir "$out"' EXIT
xcrun --sdk iphoneos clang -target arm64-apple-ios17 -Wall -Wextra -Werror "${flags[@]}" -c ../FonadoAI/FonadoWatchCard.c -o "$out/WatchCard.o"
xcrun --sdk macosx clang -O2 -Wall -Wextra -Werror -Wl,-dead_strip "${flags[@]}" WatchCardChecks.c -o "$out/WatchCardChecks"
"$out/WatchCardChecks"
