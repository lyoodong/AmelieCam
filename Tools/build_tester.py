#!/usr/bin/env python3
"""film_engine.c와 LUT를 담은 GradeTester.html(사진 시험)과 WebCamera.html(웹 카메라)을 만든다.

사용법: python3 Tools/build_tester.py [zig 실행 파일 경로]
엔진이나 LUT를 바꾼 뒤 다시 실행한다. Zig(https://ziglang.org)가 필요하다.
"""
import base64
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent
zig = sys.argv[1] if len(sys.argv) > 1 else "zig"
exports = ["tester_load", "tester_render", "tester_crop_y", "tester_crop_height", "malloc", "free"]

with tempfile.TemporaryDirectory() as folder:
    wasm = pathlib.Path(folder) / "film.wasm"
    subprocess.run([zig, "cc", "-O3", "-msimd128", "-target", "wasm32-wasi", "-mexec-model=reactor", "-s",
                    "-I", str(root / "AmelieCam"), str(root / "Tools/tester/wasm_main.c"),
                    str(root / "AmelieCam/film_engine.c"), "-o", str(wasm),
                    *(f"-Wl,--export={name}" for name in exports)], check=True)
    encoded = base64.b64encode(wasm.read_bytes()).decode()

looks = {"Amelie": "아멜리에", "Amelie2": "아멜리에 2", "Amelie3": "아멜리에 3", "Amelie4": "아멜리에 4",
         "ChungkingExpress": "중경삼림", "ChungkingExpress2": "중경삼림 2",
         "CallMeByYourName": "콜 미 바이 유어 네임", "LaLaLand": "라라랜드", "LaLaLand2": "라라랜드 2"}
luts = "\n".join(f'<script type="text/plain" data-look="{label}">'
                 + (root / f"LUT/{name}.cube").read_text(encoding="utf-8") + "</script>"
                 for name, label in looks.items())
for template, output in {"template.html": "GradeTester.html", "camera.html": "WebCamera.html"}.items():
    page = (root / "Tools/tester" / template).read_text(encoding="utf-8")
    page = page.replace("__WASM__", encoded).replace("__LUTS__", luts)
    (root / output).write_text(page, encoding="utf-8", newline="\n")
