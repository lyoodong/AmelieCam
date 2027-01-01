#!/bin/sh
# GPU와 C 엔진의 결과가 같은지 검사한다. 맥과 Xcode가 필요하다.
set -e
root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/GRCam"
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
for name in gr_engine lens_blur; do clang -O3 -I "$app" -c "$app/$name.c" -o "$folder/$name.o"; done
# 앱을 빌드하는 Xcode의 기본값과 같게 빠른 계산을 켠다. 그래도 Engine.metal의 설정이 이겨야 한다.
xcrun metal -ffast-math -I "$app" "$app/Engine.metal" -o "$folder/default.metallib"
cp "$root/Tools/check/gpu.swift" "$folder/main.swift"
swiftc -O -import-objc-header "$app/Bridging-Header.h" "$folder/main.swift" "$app/GPUEngine.swift" "$folder/gr_engine.o" "$folder/lens_blur.o" -o "$folder/gpu"
"$folder/gpu" "$app/Assets.xcassets/LUT/tno5.dataset/tno5.lut"
