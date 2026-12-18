#!/bin/zsh
set -e
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
SUPPORT="$SDK/System/iOSSupport/System/Library/Frameworks"

# Dobby provides inline-hook trampolines; rebuild it only when missing.
mkdir -p .build
if [[ ! -f .build/libdobby.a ]]; then
  ./src/vendor/build_dobby.sh "$SDK" "$SUPPORT" .build >/dev/null
fi

xcrun --sdk macosx clang -target arm64-apple-ios15.0-macabi \
  -isysroot "$SDK" \
  -iframework "$SUPPORT" \
  -dynamiclib -fobjc-arc -fblocks -O2 -std=c++20 -w \
  -Xlinker -no_adhoc_codesign \
  -Isrc -Isrc/Core -Isrc/vendor/dobby/include \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore -framework ImageIO \
  -lc++ -o libUnityDesktopModeSkeleton.dylib \
  src/Core/il2cpp_Core.mm \
  src/Nap/runtime.mm src/Nap/UI.mm src/Nap/Input.mm src/Nap/RenderScaleTrace.mm \
  src/Yuanshen/runtime.mm src/Yuanshen/UI.mm src/Yuanshen/Input.mm src/Yuanshen/RenderScaleTrace.mm src/runtime.mm \
  .build/libdobby.a
codesign -f -s - --timestamp=none libUnityDesktopModeSkeleton.dylib
echo "built: libUnityDesktopModeSkeleton.dylib"
