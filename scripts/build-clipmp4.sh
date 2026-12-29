#!/usr/bin/env bash
# Build the client's static clipmp4 library locally (third_party/clipmp4) and print the
# Odin linker flag to use it. CI builds and links the same library in
# .github/actions/setup/action.yml.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="${CLIPMP4_BUILD:-$root/build/clipmp4}"
args=(-DCMAKE_BUILD_TYPE=Release)
if [ "$(uname -s)" = "Darwin" ]; then
  args+=(-DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
fi

cmake -S "$root/third_party/clipmp4" -B "$build" "${args[@]}"
cmake --build "$build" -j

if [ -f "$build/libclipmp4.a" ]; then
  lib="$build/libclipmp4.a"
elif [ -f "$build/Release/clipmp4.lib" ]; then
  lib="$build/Release/clipmp4.lib"
else
  echo "built, but no libclipmp4.a or clipmp4.lib found under $build" >&2
  exit 1
fi
echo "built $lib"
echo "Odin linker flag: -extra-linker-flags:-L$build"
