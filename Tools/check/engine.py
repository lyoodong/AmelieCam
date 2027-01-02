#!/usr/bin/env python3
"""현상 엔진과 배경 흐림을 검사한다. gcc만 있으면 된다.

사용법: python3 Tools/check/engine.py
1. 메모리·정의되지 않은 동작 검사를 켜고 여러 크기에서 실행, 나눠 돌려도 결과가 같은지
2. 색: 회색이 회색으로 남고 밝기가 측정한 GR 곡선과 같은지, 어둡게 현상해도 하얀 곳이 하얀지
3. HDF: 무늬의 굵기마다 대비가 줄어드는 비율이 실제 GR IIIx HDF와 같은지, 전체 밝기는 그대로인지
4. 입자: 끄면 그대로이고, 켜면 색과 전체 밝기는 그대로 둔 채 밝기만 흔들리는지
5. 촬영 화면: 색을 입혀도 밝기 순서가 뒤집히지 않고 흰색은 흰색, 회색은 회색인지, 사진을 화면의 밝기에 맞추는지
6. 룩: 필름 색과 인화지를 입혀도 밝기가 뒤집히거나 계단이 지지 않는지, 촬영 화면과 사진의 색이 같은지
7. 배경 흐림: 초점이 맞은 곳은 원본 그대로이고 나머지는 흐려지는지
8. 미리 구한 거리: 촬영 화면과 사진이 움직인 만큼을 찾아 맞추고, 피사체만 움직이면 알아채는지
"""
import ctypes
import math
import os
import pathlib
import random
import re
import struct
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parent.parent.parent
here, app = root / "Tools/check", root / "GRCam"
failed = False


def report(ok, text):
    global failed
    failed |= not ok
    print("ok  " if ok else "FAIL", text)


def pack(values):
    return struct.pack(f"<{len(values)}e", *values)


def gray_row(values):
    """밝기 목록 → RGBA 16비트 실수 한 줄"""
    return pack([v for value in values for v in (value, value, value, 1)])


with tempfile.TemporaryDirectory() as name:
    folder = pathlib.Path(name)
    source, output = folder / "input.half", folder / "output.rgba"
    strict = ["gcc", "-g", "-O1", "-Wno-unknown-pragmas", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I", app]
    subprocess.run([*strict, here / "render.c", app / "gr_engine.c", "-o", folder / "render", "-lm"], check=True)
    subprocess.run([*strict, here / "blur.c", app / "lens_blur.c", "-o", folder / "blur", "-lm"], check=True)
    subprocess.run([*strict, here / "match.c", app / "frame_match.c", "-o", folder / "match"], check=True)

    def render(width, height, gain=1.0, hdf=0.0, sharpen=0.0, grain=0.0, shoulder=0.0, **extra):
        run = subprocess.run([folder / "render", source, str(width), str(height), output, str(gain), str(hdf), str(sharpen), str(grain), str(shoulder)],
                             capture_output=True, text=True, env={**os.environ, **extra})
        if run.returncode:
            report(False, f"현상 {width}x{height} HDF {hdf}: {run.stderr[:600]}")
            sys.exit(1)
        return output.read_bytes()

    # 1. 색 그라데이션, 하얗게 잘린 등, 음수와 1을 넘는 값, 잡음
    noise = random.Random(1)
    for width, height in ((1, 1), (3, 200), (480, 360), (2100, 90)):
        source.write_bytes(pack([v for y in range(height) for x in range(width) for v in (
            *((3.0,) * 3 if (x // 40 + y // 40) % 9 == 4 else
              (x / width + noise.uniform(-.02, .02), y / height + noise.uniform(-.02, .02), (x + y) / (width + height) - .1)), 1.0)]))
        for hdf in (0, 1):
            whole = render(width, height, 1.4, hdf, -1, hdf, BAND="100000")
            report(whole == render(width, height, 1.4, hdf, -1, hdf, BAND="7"), f"{width}x{height} HDF와 입자 {hdf}: 나눠 돌려도 같은 결과")
    source.write_bytes(struct.pack("<4H", 0x7E00, 0x7C00, 0xFC00, 0x3C00) * 64 * 64)
    render(64, 64, 1, 1, -1)
    report(True, "숫자가 아닌 값과 무한대가 들어와도 멈추지 않음")

    # 2. 곡선 위의 점과 비교한다. 흩뜨린 반올림 때문에 1까지는 다를 수 있다.
    curve = [float(v) for v in re.findall(r"[\d.]+(?=f)", (app / "gr_curve.h").read_text().split("{", 2)[2])]
    levels = [i / 32 for i in range(33)]
    source.write_bytes(gray_row([v * v for v in levels for _ in range(16)]) * 16)
    data = render(33 * 16, 16)
    middle = [data[(8 * 33 * 16 + i * 16 + 8) * 4:][:3] for i in range(33)]
    worst = max(abs(m[1] - curve[i * 8] * 255) for i, m in enumerate(middle))
    report(len(curve) == 257 and all(len(set(m)) == 1 for m in middle) and worst <= 1.01, f"회색은 회색으로, GR 곡선과의 차이 최대 {worst:.2f}")
    data = render(33 * 16, 16, 0.7)
    middle = [data[(8 * 33 * 16 + i * 16 + 8) * 4 + 1] for i in range(33)]
    report(middle[-1] == 255 and middle == sorted(middle), f"0.7배로 어둡게 현상해도 가득 찬 곳은 흰색({middle[-1]}), 밝기 역전 없음")

    # 3. 회색 위의 약한 줄무늬. 켠 것과 끈 것의 대비를 나눈다. 값은 같은 장면을 켜고 끄고 찍은 두 쌍에서 쟀다.
    width, height = 3000, 40
    for cycles, measured in ((26, 0.93), (96, 0.87), (137, 0.85), (485, 0.67), (611, 0.64)):
        wave = [0.2 + 0.06 * math.sin(2 * math.pi * cycles * x / width) for x in range(width)]
        source.write_bytes(gray_row(wave) * height)
        swings = []
        for hdf in (0, 1):
            data = render(width, height, 1, hdf)
            total = [0.0, 0.0]
            for x in range(width // 4, width * 3 // 4):
                value = sum(data[(y * width + x) * 4 + 1] for y in range(16, 24)) / 8
                angle = 2 * math.pi * cycles * x / width
                total[0] += value * math.sin(angle)
                total[1] += value * math.cos(angle)
            swings.append(math.hypot(*total))
        ratio = swings[1] / swings[0]
        report(abs(ratio - measured) < 0.05, f"HDF, 긴 변에 줄무늬 {cycles}개: 대비 {ratio:.2f}배 (실제 GR {measured:.2f}배)")
    source.write_bytes(gray_row([0.2] * 600) * 400)
    flat = [render(600, 400, 1, hdf) for hdf in (0, 1)]
    report(max(abs(a - b) for a, b in zip(*flat)) <= 1, "HDF: 고른 면의 밝기는 그대로")
    source.write_bytes(b"".join(gray_row([1.0 if abs(x - 300) < 6 and abs(y - 200) < 6 else 0.004 for x in range(600)]) for y in range(400)))
    glow = [render(600, 400, 1, hdf)[(200 * 600 + 312) * 4 + 1] for hdf in (0, 1)]
    report(glow[1] > glow[0] + 10, f"HDF: 밝은 등 둘레가 밝아짐 {glow[0]} → {glow[1]}")

    # 4. 고른 회색에 입자를 입혀 흔들림을 잰다. 화각이 달라 크기가 달라도 세기와 굵기가 같아야 한다.
    def spread(values):
        mean = sum(values) / len(values)
        return mean, math.sqrt(sum((v - mean) ** 2 for v in values) / len(values))

    shakes = {}
    for width, grain in ((2419, 0), (2419, 0.3), (2419, 1), (3456, 1)):
        source.write_bytes(gray_row([0.18] * width) * 96)
        data = render(width, 96, grain=grain)
        values = data[1::4]
        mean, shake = spread(values)
        step = round(width / 1200)  # 긴 변의 1/1200만큼 떨어진 두 점이 얼마나 닮았는지로 굵기를 잰다
        alike = sum((a - mean) * (b - mean) for a, b in zip(values[:width * 90], values[step:])) / (width * 90) / max(shake, 1e-9) ** 2
        shakes[width, grain] = (mean, shake, alike, data[0::4] == values == data[2::4])
    flat, weak, full, wide = shakes.values()
    report(flat[1] < 0.6 and 1.8 < weak[1] < 2.8 and 6.5 < full[1] < 8.5, f"입자: 흔들림 0% {flat[1]:.1f}, 30% {weak[1]:.1f}, 100% {full[1]:.1f} (0~255)")
    report(all(abs(s[0] - flat[0]) < 0.3 and s[3] for s in shakes.values()), "입자: 회색은 회색으로, 전체 밝기는 그대로")
    report(abs(full[1] - wide[1]) < 0.5 and abs(full[2] - wide[2]) < 0.15, f"입자: 40mm와 28mm의 굵기가 같음(닮음 {full[2]:.2f}, {wide[2]:.2f})")

    # 5. 촬영 화면. 회색은 사진과 같은 곡선을 지나야 하고, 진한 색은 옅어져야 한다.
    library = folder / "view.so"
    subprocess.run(["gcc", "-O2", "-shared", "-fPIC", "-Wno-unknown-pragmas", app / "gr_engine.c", "-o", library, "-lm"], check=True)
    engine = ctypes.CDLL(str(library))
    engine.gr_view_create.restype, engine.gr_view_create.argtypes = ctypes.c_void_p, [ctypes.c_float, ctypes.c_float, ctypes.c_float, ctypes.c_void_p]
    engine.gr_view_run.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int32, ctypes.c_int32, ctypes.c_int32]
    engine.gr_view_destroy.argtypes = [ctypes.c_void_p]
    engine.gr_light.restype, engine.gr_light.argtypes = ctypes.c_float, [ctypes.c_uint8]

    def show(pixels, gain, shoulder=0.0, fade=0.0):
        view = engine.gr_view_create(gain, shoulder, fade, None)
        buffer = ctypes.create_string_buffer(pixels, len(pixels))
        engine.gr_view_run(view, buffer, len(pixels) // 4, 0, 1)
        engine.gr_view_destroy(view)
        return buffer.raw

    def srgb(v):
        return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4

    def tone(light):
        place = math.sqrt(min(light, 1)) * 256
        low = min(int(place), 255)
        return (curve[low] + (curve[low + 1] - curve[low]) * (place - low)) * 255

    report(max(abs(engine.gr_light(i) - srgb(i / 255)) for i in range(256)) < 1e-6, "촬영 화면: 화면 값 → 빛의 양")
    grays = bytes(v for i in range(256) for v in (i, i, i, 255))
    for gain in (0.35, 1.0, 2.0):
        shown = show(grays, gain)
        line = shown[0::4]
        worst = max(abs(line[i] - tone(srgb(i / 255) * gain)) for i in range(256) if gain >= 1 or srgb(i / 255) < 0.6)
        report(line == shown[1::4] == shown[2::4] and list(line) == sorted(line) and line[255] == 255 and worst < 2.5,
               f"촬영 화면 {gain}배: 회색은 회색, 흰색은 흰색, 사진과의 차이 최대 {worst:.1f}")
    grays = bytes(v for i in range(256) for v in (i, i, i, 255))
    lifted = show(grays, 1.0, fade=0.06)[0::4]
    plain = show(grays, 1.0)[0::4]
    report(lifted[0] > plain[0] + 10 and lifted[255] == 255 and list(lifted) == sorted(lifted) and all(a >= b for a, b in zip(lifted, plain)),
           f"촬영 화면 fade: 그림자 들림({plain[0]}→{lifted[0]}), 흰색은 흰색, 역전 없음")
    red = show(bytes((200, 60, 60, 255)), 1.0)
    pure = [tone(srgb(v / 255)) for v in (200, 60, 60)]
    report(red[0] - red[1] < pure[0] - pure[1] and red[1] == red[2], "촬영 화면: 진한 색은 옅어짐")

    # 하이라이트 롤오프: 밝은 곳을 눌러 하늘이 하얗게 날아가지 않게 하고, 중간 밝기는 거의 그대로 둔다.
    steps = [i / 64 for i in range(65)]
    source.write_bytes(gray_row([v * v for v in steps for _ in range(16)]) * 16)
    for shoulder in (0.3, 0.5):
        plain = render(16 * len(steps), 16, 1.0)
        bent = render(16 * len(steps), 16, 1.0, shoulder=shoulder)
        pm = [plain[(8 * 16 * len(steps) + i * 16 + 8) * 4 + 1] for i in range(len(steps))]
        bm = [bent[(8 * 16 * len(steps) + i * 16 + 8) * 4 + 1] for i in range(len(steps))]
        mid = len(steps) // 4  # 중간 밝기 근처
        mids_kept = all(abs(a - b) <= 6 for a, b in zip(pm[:mid], bm[:mid]))
        tops_lower = all(b <= a for a, b in zip(pm, bm)) and bm[-8] < pm[-8] - 2
        report(mids_kept and tops_lower and bm == sorted(bm) and bm[-1] == 255,
               f"하이라이트 롤오프 {shoulder}: 밝은 곳 눌림(상위 {pm[-8]}→{bm[-8]}), 중간 유지, 흰색은 흰색, 역전 없음")

    # 6. 룩
    engine.gr_look_create.restype, engine.gr_look_create.argtypes = ctypes.c_void_p, [ctypes.c_char_p, ctypes.c_int32, ctypes.c_int32]
    engine.gr_look_apply.argtypes = [ctypes.c_void_p, ctypes.c_float * 3]
    engine.gr_look_destroy.argtypes = [ctypes.c_void_p]

    def apply(look, *color):
        rgb = (ctypes.c_float * 3)(*color)
        engine.gr_look_apply(look, rgb)
        return [v * 255 for v in rgb]

    paths = {path.stem: path for path in sorted((app / "Assets.xcassets/LUT").glob("*.dataset/*.lut"))}
    identity = b"".join(struct.pack("<3H", *(round(v * 65535 / 32) for v in (r, g, b))) for b in range(33) for g in range(33) for r in range(33))
    plain = engine.gr_look_create(identity, len(identity), 0)
    colors = [[noise.random() for _ in range(3)] for _ in range(400)]
    report(max(abs(a - b * 255) for color in colors for a, b in zip(apply(plain, *color), color)) < 0.02, "룩: 아무것도 바꾸지 않는 LUT는 색을 그대로 둠")
    report(engine.gr_look_create(identity, len(identity) - 1, 0) is None, "룩: 잘린 LUT 파일은 거절")
    printed = engine.gr_look_create(None, 0, 1)
    ramp = [apply(printed, *[i / 255] * 3) for i in range(256)]
    report(all(max(c) - min(c) < 0.02 for c in ramp) and [c[0] for c in ramp] == sorted(c[0] for c in ramp) and
           abs(ramp[0][0] - 25.8) < 2 and abs(ramp[255][0] - 211) < 2, f"인화지: 회색은 회색, 검정은 {ramp[0][0]:.0f}, 흰색은 {ramp[255][0]:.0f}")
    bent, stepped, apart = [], [], []
    seen = bytes(v for color in colors for v in (*(round(c * 255) for c in color), 255))
    before = show(seen, 1.0)
    for name, path in paths.items():
        lut = path.read_bytes()
        for uses_print in (0, 1):
            look = engine.gr_look_create(lut, len(lut), uses_print)
            grays_out = [sum(w * v for w, v in zip((0.2126, 0.7152, 0.0722), apply(look, *[i / 255] * 3))) for i in range(256)]
            bent.append(min(b - a for a, b in zip(grays_out, grays_out[1:])))
            stepped.append(max(b - a for a, b in zip(grays_out, grays_out[1:])))
            view = engine.gr_view_create(1.0, 0.0, 0.0, look)
            buffer = ctypes.create_string_buffer(seen, len(seen))
            engine.gr_view_run(view, buffer, len(seen) // 4, 0, 1)
            engine.gr_view_destroy(view)
            apart.append(max(abs(buffer.raw[i * 4 + c] - v) for i in range(len(colors))
                             for c, v in enumerate(apply(look, *(before[i * 4 + k] / 255 for k in range(3))))))
            engine.gr_look_destroy(look)
    report(len(paths) == 16 and min(bent) > -0.05 and max(stepped) < 4, f"필름 {len(paths)}개: 밝기 역전 없음, 회색 한 칸의 가장 큰 변화 {max(stepped):.1f}")
    report(max(apart) < 3, f"촬영 화면의 룩은 사진의 룩과 같음(최대 차이 {max(apart):.1f})")
    width, height = 480, 360
    source.write_bytes(pack([v for y in range(height) for x in range(width) for v in (x / width, y / height, (x + y) / (width + height), 1.0)]))
    look = {"LUT": str(paths["tno5"]), "PRINT": "1"}
    whole = render(width, height, 1.4, 1, -1, 0.3, BAND="100000", **look)
    report(whole == render(width, height, 1.4, 1, -1, 0.3, BAND="7", **look) != render(width, height, 1.4, 1, -1, 0.3), "룩: 나눠 돌려도 같은 결과")

    # 7. 배경 흐림
    def blur(width, height, depth, size, *focus, **extra):
        out = folder / "blur.half"
        run = subprocess.run([folder / "blur", source, str(width), str(height), depth, *map(str, size), out, *map(str, focus)],
                             capture_output=True, text=True, env={**os.environ, **{k: str(v) for k, v in extra.items()}})
        if run.returncode:
            report(False, f"배경 흐림 {width}x{height}: {run.stderr[:600]}")
            sys.exit(1)
        return out.read_bytes()

    def line(data, width, y):
        return [round(v, 4) for v in struct.unpack(f"<{width * 4}e", data[y * width * 8:][:width * 8])[::4]]

    def swing(values):
        return max(values) - min(values)

    def stripes(width, half):
        return [0.8 if x // half % 2 else 0.01 for x in range(width)]

    # 초점이 멀수록, 세기가 약할수록 덜 흐려야 하고, 거리가 고르게 변하면 흐림도 끊기지 않고 커져야 한다.
    depth, width, height = folder / "depth.f32", 1200, 300
    depth.write_bytes(b"".join(struct.pack("<f", 1 - 0.9 * x / 119) for _ in range(30) for x in range(120)))
    source.write_bytes(gray_row(stripes(width, 4)) * height)
    contrasts = []
    for diopters, strength in ((2, 1), (0.5, 1), (2, 0.3)):
        shown = line(blur(width, height, depth, (120, 30), 0, 0.5, DIOPTERS=diopters, STRENGTH=strength), width, height // 2)
        contrasts.append([swing(shown[x:x + 24]) for x in range(0, width - 24, 24)])
    near, far, weak = contrasts
    jump = max(a - b for a, b in zip(far, far[1:]))
    report(sum(near) < sum(far) and sum(near) < sum(weak) and near[0] == far[0] and jump < 0.3,
           f"흐림의 변화: 50cm {sum(near) / len(near):.2f} < 2m {sum(far) / len(far):.2f}, 세기 30% {sum(weak) / len(weak):.2f}, 옆 칸과의 차이 {jump:.2f}")

    # 하늘(0)에 초점을 맞추면 렌즈의 작은 오차 때문에 먼 건물(0.15)까지 흐려지면 안 된다. 바로 앞(1)은 흐려야 한다.
    width, height = 1200, 900
    depth.write_bytes(b"".join(struct.pack("<f", (0.0, 0.15, 1.0)[x // 40]) for _ in range(90) for x in range(120)))
    source.write_bytes(gray_row(stripes(width, 4)) * height)
    for diopters in (0, 0.0645, 0.2):
        shown = line(blur(width, height, depth, (120, 90), 0.15, 0.5, DIOPTERS=diopters), width, height // 2)
        sky, building, front = (swing(shown[x:x + 60]) for x in (150, 570, 970))
        report(sky > 0.78 and building > 0.7 and front < 0.4,
               f"먼 초점, 렌즈 오차 {diopters}: 하늘 {sky:.2f}, 먼 건물 {building:.2f}는 선명하고 바로 앞은 {front:.2f}로 흐림")

    # 멀리 있는 작은 조명은 얼룩이나 줄무늬 없이 고른 원으로 번져야 한다. 멀리서는 다섯에 하나만 읽으므로 확인한다.
    width, height = 1000, 400
    depth.write_bytes(b"".join(struct.pack("<f", 1.0 if x < 25 else 0.05) for _ in range(40) for x in range(100)))
    dark = gray_row([0.01] * width)
    source.write_bytes(b"".join(gray_row([60.0 if x == 700 and y == 200 else 0.01 for x in range(width)]) if y == 200 else dark for y in range(height)))
    shown = blur(width, height, depth, (100, 40), 0.1, 0.5, DIOPTERS=2, STRENGTH=0.93)
    near = {(x, y): struct.unpack_from("<e", shown, ((200 + y) * width + 700 + x) * 8)[0] - 0.01 for y in range(-40, 41) for x in range(-40, 41)}
    brightest = max(near.values())
    radius = math.sqrt(sum(v > brightest * 0.4 for v in near.values()) / math.pi)
    disc = [v for (x, y), v in near.items() if math.hypot(x, y) < radius - 4]
    uneven = swing(disc) / (sum(disc) / len(disc))
    report(18 < radius < 32 and uneven < 0.05, f"먼 조명: 반지름 {radius:.0f}픽셀의 원으로 번지고, 안의 밝기 차이 {uneven * 100:.0f}%")

    # 왼쪽은 가깝고 오른쪽은 먼 줄무늬. 왼쪽에 초점을 맞춘다. 물체를 주어도 그 안의 먼 곳은 거리만큼 흐려야 한다.
    # 추정한 거리의 경계가 물체의 윤곽과 조금 어긋나면 윤곽을 따라야 한다. 안쪽은 선명하고 바깥은 흐리다.
    depth.write_bytes(b"".join(struct.pack("<f", 5.0 if x < 20 else 1.0) for _ in range(30) for x in range(40)))
    subject = folder / "subject.gray"
    for width, height in ((480, 360), (1700, 1275), (900, 1200)):
        row = gray_row(stripes(width, 6))
        source.write_bytes(row * height)
        original = line(row, width, 0)
        shown = line(blur(width, height, depth, (40, 30), 0.25, 0.5, DIOPTERS=2), width, height // 2)
        inside, outside = slice(width // 8, width * 3 // 8), slice(width * 5 // 8, width * 7 // 8)
        report(shown[inside] == original[inside] and swing(shown[outside]) < 0.3,
               f"배경 흐림 {width}x{height}: 초점 안은 원본 그대로, 밖의 줄무늬 대비 0.79 → {swing(shown[outside]):.2f}")
        subject.write_bytes(bytes(255 if x < width * 3 // 4 else 0 for x in range(width)) * height)
        shown = line(blur(width, height, depth, (40, 30), 0.25, 0.5, DIOPTERS=2, SUBJECT=subject), width, height // 2)
        inside, behind, outside = slice(width // 8, width * 3 // 8), slice(width * 5 // 8, width * 11 // 16), slice(width * 13 // 16, width * 15 // 16)
        report(shown[inside] == original[inside] and swing(shown[behind]) < 0.3 and swing(shown[outside]) < 0.3,
               f"물체 {width}x{height}: 초점 안은 원본 그대로, 물체 안의 먼 곳 0.79 → {swing(shown[behind]):.2f}, 밖 {swing(shown[outside]):.2f}")
        fine = folder / "fine.f32" # 거리 모델의 출력과 같은 크기
        fine.write_bytes(struct.pack("<1036f", *(5.0 if x < 518 else 1.0 for x in range(1036))) * 784)
        for shift in (-1, 1):
            edge = width // 2 + shift * max(width, height) // 128
            subject.write_bytes(bytes(255 if x < edge else 0 for x in range(width)) * height)
            shown = line(blur(width, height, fine, (1036, 784), 0.25, 0.5, DIOPTERS=2, SUBJECT=subject), width, height // 2)
            kept, blurred = swing(shown[edge - 18:edge - 4]), swing(shown[edge + 8:edge + 32])
            report(kept > 0.7 and blurred < 0.45, f"물체의 윤곽 {width}x{height}, 거리와 {edge - width // 2:+d}픽셀 어긋남: 안쪽 {kept:.2f}, 바깥 {blurred:.2f}")

    # 손이 떨리고 밝기가 달라도 자리를 찾아야 하고, 가운데의 물체만 움직이면 가장 다른 칸이 낮아야 한다.
    for dx, dy, turn, light, moved in ((0, 0, 0, 1, 0), (0.02, -0.01, 0, 0.4, 0), (-0.03, 0.03, 0.02, 0.7, 0), (0.07, 0.05, 0, 1, 0), (0.01, 0, 0, 1, 0.1)):
        out = subprocess.run([folder / "match", *map(str, (dx, dy, turn, light, moved))], stdout=subprocess.PIPE, check=True, text=True).stdout.split()
        off, alike, worst, wrong = map(float, out[:4])
        good = off < 0.004 and wrong < 0.008 and out[4] == "1" and (worst < 0.6 if moved else worst > 0.9 and alike > 0.95)
        report(good, f"미리 구한 거리: {dx * 100:+.0f}%, {dy * 100:+.0f}%, 회전 {turn}, 밝기 {light}, 물체 {moved * 100:.0f}% 움직임 "
                     f"→ 오차 {off * 100:.2f}%, 같은 정도 {alike:.2f}, 가장 다른 칸 {worst:.2f}")
sys.exit(failed)
