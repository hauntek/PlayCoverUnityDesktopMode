#!/bin/zsh
set -e
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx clang -target arm64-apple-ios15.0-macabi \
  -isysroot "$SDK" \
  -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" \
  -dynamiclib -fobjc-arc -fblocks -O2 -std=c++20 -w \
  -Isrc -Isrc/Core \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore \
  -lc++ -o libUnityDesktopModeSkeleton.dylib \
  src/Core/il2cpp_Core.mm \
  src/Nap/runtime.mm src/Nap/UI.mm src/Nap/Input.mm \
  src/Yuanshen/runtime.mm src/Yuanshen/UI.mm src/Yuanshen/Input.mm src/runtime.mm
codesign -f -s - --timestamp=none libUnityDesktopModeSkeleton.dylib
echo "built: libUnityDesktopModeSkeleton.dylib"
