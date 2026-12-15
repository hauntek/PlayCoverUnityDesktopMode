#!/bin/zsh
# Builds the vendored Dobby (Dobby v2 fork, arm64 Mac Catalyst) into a static library.
# Usage: build_dobby.sh <macos-sdk> <ios-support-frameworks> <output-dir>
set -eu

dobby="${0:A:h}/dobby"
sdk="$1"
support="$2"
output="$3"
mkdir -p "$output"

target=arm64-apple-ios15.0-macabi
includes=(-I"$dobby/include" -I"$dobby/src" -I"$dobby/third_party/xdl"
          -I"$dobby/third_party/keystone/include")
common=(-target "$target" -isysroot "$sdk" -iframework "$support" -O2 -w)

sources=(
  src/main.cpp
  src/hooker.cpp
  src/stealth.cpp
  src/logger.cpp
)

objects=()
for source in "${sources[@]}"; do
  object="$output/$(basename "${source}" .cpp).obj"
  xcrun --sdk macosx clang++ $common -std=c++17 -DDOBBY_STEALTH=1 "${includes[@]}" \
    -c "$dobby/$source" -o "$object"
  objects+=("$object")
done

rm -f "$output/libdobby.a"
ar rcs "$output/libdobby.a" "${objects[@]}"
print -r -- "$output/libdobby.a"
