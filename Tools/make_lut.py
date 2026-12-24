#!/usr/bin/env python3
"""아멜리에 룩 3D LUT 생성기 (표준 라이브러리만 사용).

사용법: python3 Tools/make_lut.py LUT/Amelie.cube [미리보기.png]
입출력 모두 sRGB 인코딩 값(0~1) 기준. 영화에서 추출한 값이 아니라
금빛 하이라이트 / 녹색 섀도 / 진한 빨강 / 억제된 파랑을 재현한 근사 룩.
"""
import colorsys
import math
import struct
import sys
import zlib

SIZE = 33


def clamp(x):
    return min(1.0, max(0.0, x))


def smooth(a, b, x):
    t = clamp((x - a) / (b - a))
    return t * t * (3 - 2 * t)


def mix(a, b, t):
    return a + (b - a) * t


def near(hue, center, width):
    """hue(도)가 center에 가까울수록 1, width 이상 떨어지면 0."""
    d = abs((hue - center + 180) % 360 - 180)
    return 0.5 + 0.5 * math.cos(math.pi * d / width) if d < width else 0.0


def amelie(r, g, b):
    # 1. 색상별 보정: 빨강은 진하게, 녹색은 올리브로, 파랑은 눌러서 청록으로
    h, s, v = colorsys.rgb_to_hsv(r, g, b)
    hue = h * 360
    red, green, blue = near(hue, 0, 40), near(hue, 125, 70), near(hue, 225, 75)
    hue += -22 * green - 28 * blue
    s = clamp(s * (1 + 0.18 * red - 0.12 * green - 0.42 * blue))
    v *= 1 - s * (0.08 * red + 0.12 * green + 0.15 * blue)  # 무채색에는 영향 없음
    r, g, b = colorsys.hsv_to_rgb((hue % 360) / 360, s, v)

    # 2. 톤: 완만한 S커브 + 살짝 뜬 블랙 + 눌린 화이트
    def tone(x):
        return 0.025 + 0.95 * mix(x, x * x * (3 - 2 * x), 0.38)

    r, g, b = tone(r), tone(g), tone(b)

    # 3. 스플릿 톤: 섀도 녹색, 미드~하이라이트 금색
    y = 0.2126 * r + 0.7152 * g + 0.0722 * b
    shadow = 1 - smooth(0.0, 0.55, y)
    light = smooth(0.15, 0.85, y)
    r *= mix(1.0, 0.88, shadow) * mix(1.0, 1.045, light)
    g *= mix(1.0, 1.04, shadow) * mix(1.0, 1.000, light)
    b *= mix(1.0, 0.78, shadow) * mix(1.0, 0.77, light)
    # 진한 빨강은 녹색 섀도에 탁해지지 않도록 되돌림
    r *= 1 + 0.12 * red * s
    return clamp(r), clamp(g), clamp(b)


def write_cube(path):
    n = SIZE - 1
    with open(path, "w", newline="\n") as f:
        f.write(f'TITLE "Amelie"\nLUT_3D_SIZE {SIZE}\n')
        for b in range(SIZE):
            for g in range(SIZE):
                for r in range(SIZE):  # R이 가장 빠르게 변함
                    f.write("%.6f %.6f %.6f\n" % amelie(r / n, g / n, b / n))


def write_preview(path):
    """위: 원본 / 아래: 적용 후. 색 견본, 그레이 램프, 색상환 띠."""
    patches = [(115, 82, 68), (194, 150, 130), (98, 122, 157), (87, 108, 67),
               (133, 128, 177), (103, 189, 170), (214, 126, 44), (80, 91, 166),
               (193, 90, 99), (94, 60, 108), (157, 188, 64), (224, 163, 46),
               (56, 61, 150), (70, 148, 73), (175, 54, 60), (231, 199, 31),
               (187, 86, 149), (8, 133, 161)]
    w = 900
    rows = []
    for fn in (lambda *c: c, amelie):
        lines = [
            [fn(*(c / 255 for c in patches[x * len(patches) // w])) for x in range(w)],
            [fn(*(x // 45 * 45 / 855,) * 3) for x in range(w)],
            [fn(*colorsys.hsv_to_rgb(x / w, 0.9, 0.9)) for x in range(w)],
            [fn(*colorsys.hsv_to_rgb(x / w, 0.45, 0.6)) for x in range(w)],
        ]
        for line in lines:
            raw = bytes(int(c * 255 + 0.5) for px in line for c in px)
            rows += [b"\0" + raw] * 60
        rows += [b"\0" + bytes(w * 3)] * 12

    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data)))

    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", struct.pack(">IIBBBBB", w, len(rows), 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


if __name__ == "__main__":
    write_cube(sys.argv[1])
    if len(sys.argv) > 2:
        write_preview(sys.argv[2])
