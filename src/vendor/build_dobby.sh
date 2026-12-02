#!/bin/zsh
# Builds the vendored Dobby (arm64, Mac Catalyst) into a static library.
# Usage: build_dobby.sh <macos-sdk> <ios-support-frameworks> <output-dir>
set -eu

dobby="${0:A:h}/dobby"
sdk="$1"
support="$2"
output="$3"
mkdir -p "$output"

target=arm64-apple-ios15.0-macabi
includes=(-I"$dobby" -I"$dobby/include" -I"$dobby/source" -I"$dobby/source/dobby"
          -I"$dobby/source/Backend/UserMode" -I"$dobby/common" -I"$dobby/external"
          -I"$dobby/external/logging" -I"$dobby/external/osbase" -I"$dobby/builtin-plugin"
          -I"$dobby/builtin-plugin/SymbolResolver")
common=(-target "$target" -isysroot "$sdk" -iframework "$support" -O2 -w)

sources=(
  source/core/assembler/assembler-arm.cc
  source/core/codegen/codegen-arm.cc
  source/InstructionRelocation/arm64/InstructionRelocationARM64.cc
  source/InterceptRouting/InstrumentRouting/instrument_routing_handler.cpp
  source/InterceptRouting/NearBranchTrampoline/near_trampoline_arm64.cc
  source/TrampolineBridge/Trampoline/trampoline_arm64.cc
  source/TrampolineBridge/ClosureTrampolineBridge/arm64/helper_arm64.cc
  source/TrampolineBridge/ClosureTrampolineBridge/arm64/closure_bridge_arm64.cc
  source/TrampolineBridge/ClosureTrampolineBridge/arm64/ClosureTrampolineARM64.cc
  source/dobby.cpp
  source/Backend/UserMode/PlatformUtil/Darwin/ProcessRuntime.cc
  source/Backend/UserMode/UnifiedInterface/platform-posix.cc
  source/Backend/UserMode/ExecMemory/code-patch-tool-darwin.cc
  external/logging/logging.cc
  builtin-plugin/SymbolResolver/macho/macho_ctx.cc
  builtin-plugin/SymbolResolver/macho/dobby_symbol_resolver.cc
  builtin-plugin/SymbolResolver/macho/macho_file_symbol_resolver.cpp
  builtin-plugin/SymbolResolver/macho/shared_cache_ctx.cpp
)

objects=()
for source in "${sources[@]}"; do
  object="$output/$(basename "${source}" .cc).obj"
  case "$source" in
    *.cpp) object="$output/$(basename "${source}" .cpp).obj" ;;
  esac
  xcrun --sdk macosx clang++ $common -std=c++17 -DDOBBY_LOGGING_DISABLE -DBUILD_WITH_TRAMPOLINE_ASM "${includes[@]}" \
    -c "$dobby/$source" -o "$object"
  objects+=("$object")
done

# clear-cache-tool-all.c is C: compiling it as C++ breaks void-pointer arithmetic.
xcrun --sdk macosx clang -target "$target" -isysroot "$sdk" -iframework "$support" -O2 -w -std=c11 \
  "${includes[@]}" -c "$dobby/source/Backend/UserMode/ExecMemory/clear-cache-tool-all.c" \
  -o "$output/clear-cache-tool-all.o"
objects+=("$output/clear-cache-tool-all.o")

for bridge in closure_bridge_arm64 closure_trampoline_arm64; do
  xcrun --sdk macosx clang -target "$target" -isysroot "$sdk" -x assembler-with-cpp -w \
    "${includes[@]}" -c "$dobby/source/TrampolineBridge/ClosureTrampolineBridge/arm64/$bridge.asm" \
    -o "$output/$bridge.o"
  objects+=("$output/$bridge.o")
done

rm -f "$output/libdobby.a"
ar rcs "$output/libdobby.a" "${objects[@]}"
print -r -- "$output/libdobby.a"
