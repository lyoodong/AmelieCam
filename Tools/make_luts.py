#!/usr/bin/env python3
"""AmelieCam의 .cube를 앱에 넣을 작은 파일로 바꿔 에셋에 넣는다.

사용법: python3 Tools/make_luts.py ../AmelieCam/LUT
파일은 33×33×33개의 RGB이고 값마다 리틀 엔디언 16비트 정수(0~65535)다. R이 가장 빠르게 변한다.
버전을 더하면 GRCam/Film.swift의 versionCount도 고친다.
"""
import json
import pathlib
import struct
import sys

SIZE = 33
FILMS = {"tno": ("ChungkingExpress", 5), "gnr": ("Amelie", 7), "pny": ("LaLaLand", 4)}
source, assets = pathlib.Path(sys.argv[1]), pathlib.Path(__file__).resolve().parent.parent / "GRCam/Assets.xcassets/LUT"
info = {"author": "xcode", "version": 1}


def write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(content, indent=2) + "\n")


write(assets / "Contents.json", {"info": info})
for film, (cube, count) in FILMS.items():
    for version in range(1, count + 1):
        lines = (source / f"{cube}{version if version > 1 else ''}.cube").read_text().split("\n")
        assert f"LUT_3D_SIZE {SIZE}" in lines
        values = [float(v) for line in lines if line[:1] in "0123456789-" for v in line.split()]
        assert len(values) == SIZE ** 3 * 3 and 0 <= min(values) and max(values) <= 1
        name = f"{film}{version}"
        write(assets / f"{name}.dataset/Contents.json", {"data": [{"filename": f"{name}.lut", "idiom": "universal"}], "info": info})
        (assets / f"{name}.dataset/{name}.lut").write_bytes(struct.pack(f"<{len(values)}H", *(round(v * 65535) for v in values)))
