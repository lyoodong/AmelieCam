#!/usr/bin/env python3
"""LUT와 엔진을 검사한다.

사용법: python3 Tools/check/engine.py
1. 모든 LUT의 최대 계단(이웃 격자점 차이, 크면 색 경계가 얼룩진다)과 회색 밝기 역전
2. 메모리·정의되지 않은 동작 검사를 켠 엔진으로 모든 LUT와 "LUT 끄기" 실행 (gcc 필요)
3. 배경 흐림: 초점이 맞은 곳은 원본 그대로이고 나머지는 흐려지는지
"""
import pathlib
import os
import random
import struct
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
    subprocess.run(["gcc", "-g", "-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I", app,
                    here / "render.c", app / "film_engine.c", "-o", folder / "safe", "-lm"], check=True)

    size = [str(WIDTH), str(HEIGHT)]
    for lut in [*luts, pathlib.Path("-")]:
        for ratio in (("143", "100"), ("239", "100")):
            run = subprocess.run([folder / "safe", lut, *ratio, source, *size, folder / "safe.out"],
                                 capture_output=True, text=True)
            if run.returncode:
                report(False, f"{lut.stem} {ratio}: {run.stderr[:600]}")
    report(not failed, "메모리·정의되지 않은 동작 검사")

    # LUT 끄기: 회색 사진은 어느 밝기에서나 회색으로 남아야 한다. LUT를 켜면 물든다.
    source.write_bytes(bytes(value for y in range(HEIGHT) for x in range(WIDTH)
                             for value in ((255 if (x // 40 + y // 40) % 9 == 0 else x * 255 // WIDTH,) * 3 + (255,))))
    tints = {}
    for lut in ("-", luts[0]):
        subprocess.run([folder / "safe", lut, "143", "100", source, *size, folder / "gray.out"], check=True)
        data = (folder / "gray.out").read_bytes()[8:]
        tints[lut] = max(max(data[i:i + 3]) - min(data[i:i + 3]) for i in range(0, len(data), 4))
    report(tints["-"] <= 1 < tints[luts[0]], f"LUT 끄기: 회색의 색 차이 {tints['-']} (켜면 {tints[luts[0]]})")

    # 입자 슬라이더: 0.28은 기본값과 똑같고, 0.10은 회색 사진이 더 매끈해야 한다.
    gray_width, gray_height = 1430, 1000
    source.write_bytes(bytes((110, 110, 110, 255)) * (gray_width * gray_height))
    grains = {}
    for grain in (None, "0.28", "0.19", "0.10"):
        subprocess.run([folder / "safe", sorted((app.parent / "LUT").glob("*.cube"))[0], "143", "100", source,
                        str(gray_width), str(gray_height), folder / "grain.out"], check=True,
                       env={**os.environ, **({"GRAIN": grain} if grain else {})})
        grains[grain] = (folder / "grain.out").read_bytes()[8:]
    middle = lambda data: data[(gray_height // 2 * gray_width + gray_width // 2 - 200) * 4 + 1:][:1600:4]
    spread = {grain: max(middle(data)) - min(middle(data)) for grain, data in grains.items()}
    report(grains[None] == grains["0.28"] and spread["0.28"] > spread["0.19"] > spread["0.10"] > 0,
           f"입자 세기: 0.28은 기본값과 동일, 밝기 폭 {spread['0.28']} > {spread['0.19']} > {spread['0.10']}")

    # 부드러움 슬라이더: 3.1은 기본값과 똑같고, 낮출수록 윤곽이 또렷해야 한다.
    source.write_bytes((bytes((70, 70, 70, 255)) * (gray_width // 2) + bytes((170, 170, 170, 255)) * (gray_width // 2)) * gray_height)
    edges = {}
    for soften in (None, "3.1", "1.0", "0"):
        subprocess.run([folder / "safe", sorted((app.parent / "LUT").glob("*.cube"))[0], "143", "100", source,
                        str(gray_width), str(gray_height), folder / "soften.out"], check=True,
                       env={**os.environ, "GRAIN": "0", **({"SOFTEN": soften} if soften else {})})
        edges[soften] = (folder / "soften.out").read_bytes()[8:]
    steps = {soften: max(abs(a - b) for a, b in zip(middle(data)[1:], middle(data))) for soften, data in edges.items()}
    report(edges[None] == edges["3.1"] and steps["3.1"] < steps["1.0"] < steps["0"],
           f"부드러움: 3.1은 기본값과 동일, 윤곽의 가파르기 {steps['3.1']} < {steps['1.0']} < {steps['0']}")

    # 초점이 멀수록 덜 흐려야 하고, 거리가 고르게 변하면 흐림도 끊기지 않고 커져야 한다.
    subprocess.run(["gcc", "-g", "-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I", app,
                    here / "blur.c", app / "lens_blur.c", "-o", folder / "blur", "-lm"], check=True)
    depth, width, height = folder / "ramp.f32", 1200, 300
    depth.write_bytes(b"".join(struct.pack("<f", 1 - 0.9 * x / 119) for _ in range(30) for x in range(120)))
    source.write_bytes(bytes(value for x in range(width) for value in ((230,) * 3 if x // 4 % 2 else (20,) * 3) + (255,)) * height)
    contrasts = {}
    for diopters in ("2", "0.5"):
        subprocess.run([folder / "blur", source, str(width), str(height), depth, "120", "30", folder / "blur.out", "0", "0.5"],
                       check=True, capture_output=True, env={**os.environ, "DIOPTERS": diopters})
        line = (folder / "blur.out").read_bytes()[height // 2 * width * 4:][:width * 4:4]
        contrasts[diopters] = [max(line[x:x + 24]) - min(line[x:x + 24]) for x in range(0, width - 24, 24)]
    near, far = contrasts["2"], contrasts["0.5"]
    jump = max(a - b for a, b in zip(far, far[1:]))
    report(sum(near) < sum(far) and near[0] == far[0] == 210 and jump < 70,
           f"흐림의 변화: 2m 초점이 50cm 초점보다 선명({sum(far) // len(far)} > {sum(near) // len(near)}), 옆 칸과의 최대 차이 {jump}")

    # 왼쪽은 가깝고 오른쪽은 먼 줄무늬. 왼쪽에 초점을 맞춘다. 큰 사진은 줄여서 흐리는 길을 지난다.
    subprocess.run(["gcc", "-g", "-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I", app,
                    here / "blur.c", app / "lens_blur.c", "-o", folder / "blur", "-lm"], check=True)
    depth = folder / "depth.f32"
    depth.write_bytes(b"".join(struct.pack("<f", 5.0 if x < 20 else 1.0) for _ in range(30) for x in range(40)))
    for width, height in ((480, 360), (1700, 1275), (900, 1200)):
        stripes = bytes(value for x in range(width) for value in ((230,) * 3 if x // 6 % 2 else (20,) * 3) + (255,)) * height
        source.write_bytes(stripes)
        run = subprocess.run([folder / "blur", source, str(width), str(height), depth, "40", "30", folder / "blur.out",
                              "0.25", "0.5"], capture_output=True, text=True, env={**os.environ, "DIOPTERS": "2"})
        if run.returncode:
            report(False, f"배경 흐림 {width}x{height}: {run.stderr[:600]}")
            continue
        line = (folder / "blur.out").read_bytes()[height // 2 * width * 4:][:width * 4:4]
        near, far = line[width // 8:width * 3 // 8], line[width * 5 // 8:width * 7 // 8]
        report(near == stripes[:width * 4:4][width // 8:width * 3 // 8] and max(far) - min(far) < 105,
               f"배경 흐림 {width}x{height}: 초점 안 차이 0이어야 함, 초점 밖 줄무늬 대비 210 → {max(far) - min(far)}")

        # 먼 쪽의 일부를 초점이 맞은 물체로 칠하면 그 안은 거리와 상관없이 원본 그대로여야 한다.
        subject = folder / "subject.gray"
        subject.write_bytes(bytes(255 if x < width * 3 // 4 else 0 for x in range(width)) * height)
        run = subprocess.run([folder / "blur", source, str(width), str(height), depth, "40", "30", folder / "blur.out",
                              "0.25", "0.5"], capture_output=True, text=True, env={**os.environ, "DIOPTERS": "2", "SUBJECT": str(subject)})
        if run.returncode:
            report(False, f"물체 {width}x{height}: {run.stderr[:600]}")
            continue
        line = (folder / "blur.out").read_bytes()[height // 2 * width * 4:][:width * 4:4]
        inside, outside = slice(width // 8, width * 23 // 32), slice(width * 13 // 16, width * 15 // 16)
        report(line[inside] == stripes[:width * 4:4][inside] and max(line[outside]) - min(line[outside]) < 105,
               f"물체 {width}x{height}: 물체 안 차이 0이어야 함, 물체 밖 줄무늬 대비 210 → {max(line[outside]) - min(line[outside])}")

    # 위쪽은 초점이 맞은 면, 아래쪽은 가까운 것과 먼 것이 맞닿은 윤곽. 윤곽의 중간값을 초점으로 착각해 선명하게 남기면 안 된다.
    depth.write_bytes(b"".join(struct.pack("<f", 2.5 if y < 150 else 3.2 if x < 200 else 1.8) for y in range(300) for x in range(400)))
    for width, height in ((1000, 750), (1700, 1275)):
        stripes = bytes(value for x in range(width) for value in ((230,) * 3 if x // 6 % 2 else (20,) * 3) + (255,)) * height
        source.write_bytes(stripes)
        run = subprocess.run([folder / "blur", source, str(width), str(height), depth, "400", "300", folder / "blur.out",
                              "0.5", "0.2"], capture_output=True, text=True, env={**os.environ, "DIOPTERS": "2"})
        if run.returncode:
            report(False, f"맞닿은 윤곽 {width}x{height}: {run.stderr[:600]}")
            continue
        data, middle = (folder / "blur.out").read_bytes(), slice(width // 2 - 40, width // 2 + 40)
        sharp, seam = (data[int(height * y) * width * 4:][:width * 4:4][middle] for y in (0.2, 0.85))
        left = max(max(seam[x:x + 12]) - min(seam[x:x + 12]) for x in range(68))
        report(sharp == stripes[:width * 4:4][middle] and left < 105,
               f"맞닿은 윤곽 {width}x{height}: 초점 안 차이 0이어야 함, 윤곽 줄무늬 대비 210 → {left}")
sys.exit(failed)
