#!/usr/bin/env python3
"""LUT와 엔진을 검사한다.

사용법: python3 Tools/check/engine.py [zig 실행 파일 경로]
1. 모든 LUT의 최대 계단(이웃 격자점 차이, 크면 색 경계가 얼룩진다)과 회색 밝기 역전
2. 메모리·정의되지 않은 동작 검사를 켠 엔진으로 모든 LUT 실행 (gcc 필요)
3. PC용 엔진과 시험 페이지(wasm)의 결과가 바이트까지 같은지 비교
"""
import pathlib
import random
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent.parent
here = root / "Tools/check"
zig = sys.argv[1] if len(sys.argv) > 1 else "zig"
WIDTH, HEIGHT = 480, 360
MAX_STEP = 0.14  # 지금까지 실사진에서 얼룩이 없던 최댓값은 아멜리에 4의 0.135
failed = False


def report(ok, text):
    global failed
    failed |= not ok
    print("ok  " if ok else "FAIL", text)


def check_lut(path):
    rows = [tuple(map(float, line.split())) for line in path.read_text().splitlines() if line[:1].isdigit()]
    n = round(len(rows) ** (1 / 3))
    step = max(abs(a - b) for stride in (1, n, n * n) for i in range(n ** 3) if i // stride % n < n - 1
               for a, b in zip(rows[i], rows[i + stride]))
    gray = [0.2126 * r + 0.7152 * g + 0.0722 * b for r, g, b in rows[::1 + n + n * n]]
    reversals = sum(b < a for a, b in zip(gray, gray[1:]))
    report(step <= MAX_STEP and not reversals, f"{path.stem}: 최대 계단 {step:.3f}, 회색 역전 {reversals}")


luts = sorted((root / "LUT").glob("*.cube"))
for lut in luts:
    check_lut(lut)

with tempfile.TemporaryDirectory() as name:
    folder = pathlib.Path(name)
    noise = random.Random(1)
    pixels = bytearray()
    for y in range(HEIGHT):  # 색 그라데이션, 밝은 점, 잡음
        for x in range(WIDTH):
            lamp = 255 if (x // 40 + y // 40) % 9 == 0 else 0
            for value in (x * 255 // WIDTH, y * 255 // HEIGHT, (x + y) * 255 // (WIDTH + HEIGHT)):
                pixels.append(min(255, max(0, max(value, lamp) + noise.randint(-6, 6))))
            pixels.append(255)
    source = folder / "input.rgba"
    source.write_bytes(pixels)

    code = ["-I", str(root / "AmelieCam"), str(here / "render.c"), str(root / "AmelieCam/film_engine.c")]
    builds = [subprocess.Popen(["gcc", "-g", "-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", *code,
                                "-o", str(folder / "safe"), "-lm"]),
              subprocess.Popen([zig, "cc", "-O3", *code, "-o", str(folder / "native")])]
    if any([build.wait() for build in builds]):
        sys.exit("컴파일 실패")

    size = [str(WIDTH), str(HEIGHT)]
    for lut in luts:
        for ratio in (("4", "3"), ("16", "9")):
            run = subprocess.run([folder / "safe", lut, *ratio, source, *size, folder / "safe.out"],
                                 capture_output=True, text=True)
            if run.returncode:
                report(False, f"{lut.stem} {ratio}: {run.stderr[:600]}")
        subprocess.run([folder / "native", lut, "0", "0", source, *size, folder / f"{lut.stem}.native"], check=True)
    report(not failed, "메모리·정의되지 않은 동작 검사")
    subprocess.run(["node", here / "wasm.mjs", root / "GradeTester.html", source, *size,
                    *(item for lut in luts for item in (lut, folder / f"{lut.stem}.wasm"))], check=True)
    same = [(folder / f"{lut.stem}.native").read_bytes()[8:] == (folder / f"{lut.stem}.wasm").read_bytes() for lut in luts]
    report(all(same), f"PC용 엔진과 시험 페이지 결과 일치 {sum(same)}/{len(luts)}")
sys.exit(failed)
