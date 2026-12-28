#!/usr/bin/env python3
"""LUT와 엔진을 검사한다.

사용법: python3 Tools/check/engine.py
1. 모든 LUT의 최대 계단(이웃 격자점 차이, 크면 색 경계가 얼룩진다)과 회색 밝기 역전
2. 메모리·정의되지 않은 동작 검사를 켠 엔진으로 모든 LUT 실행 (gcc 필요)
3. 저장 사진의 검은 프레임과 촬영 화면의 물방울 (screen.c)
"""
import pathlib
import random
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent.parent
here = root / "Tools/check"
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

    app = root / "AmelieCam"
    for output, *code in (("safe", here / "render.c", app / "film_engine.c"),
                          ("screen", here / "screen.c", app / "film_engine.c", app / "photo_drop.c")):
        subprocess.run(["gcc", "-g", "-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                        "-I", app, *code, "-o", folder / output, "-lm"], check=True)

    size = [str(WIDTH), str(HEIGHT)]
    for lut in luts:
        for ratio in (("4", "3"), ("16", "9")):
            run = subprocess.run([folder / "safe", lut, *ratio, source, *size, folder / "safe.out"],
                                 capture_output=True, text=True)
            if run.returncode:
                report(False, f"{lut.stem} {ratio}: {run.stderr[:600]}")
    report(not failed, "메모리·정의되지 않은 동작 검사")
    run = subprocess.run([folder / "screen"], capture_output=True, text=True)
    report(not run.returncode, f"검은 프레임, 물방울 {(run.stdout + run.stderr)[:600]}")
sys.exit(failed)
