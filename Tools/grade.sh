#!/bin/bash
# 맥에서 사진에 앱과 같은 엔진을 적용한다. 사용법: bash Tools/grade.sh [--full] 사진...
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
[ "$(uname)" = Darwin ] || { echo "맥에서만 실행할 수 있습니다." >&2; exit 1; }
mkdir -p "$root/build"
xcrun swiftc -O -swift-version 5 \
    "$root/AmelieCam/FilmGradeProcessor.swift" "$root/AmelieCam/CubeLUT.swift" \
    "$root/AmelieCam/Framing.swift" "$root/Tools/grade/main.swift" \
    -o "$root/build/grade"
"$root/build/grade" "$root/LUT/Amelie.cube" "$@" | while IFS= read -r file; do
    echo "$file"
    open "$file"
done
