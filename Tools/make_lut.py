#!/usr/bin/env python3
"""영화 룩 3D LUT 생성기 (표준 라이브러리만 사용).

사용법: python3 Tools/make_lut.py [미리보기를 저장할 폴더]
LUT/ 아래에 모든 룩의 .cube를 만든다. 입출력 모두 sRGB 인코딩 값(0~1) 기준.
영화에서 추출한 값이 아니라 각 영화의 색 특징을 재현한 근사 룩이다.
"""
import colorsys
import math
import pathlib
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
    h, s, v = colorsys.rgb_to_hsv(r, g, b)
    hue = h * 360
    # 피부색(주황~붉은 계열, 중간 채도)은 색 변화를 줄여 얼굴이 붉거나 누렇게 뜨지 않게 한다.
    skin = 0.8 * near(hue, 18, 42) * smooth(0.02, 0.22, s) * (1 - smooth(0.60, 0.85, s))

    # 1. 색상별 보정: 빨강·주황은 진하게, 녹색은 올리브로, 파랑은 어둡고 깊은 청록으로
    red, orange = near(hue, 0, 40), near(hue, 40, 35)
    green, blue = near(hue, 125, 70), near(hue, 225, 75)
    hue += -16 * green - 24 * blue
    boost = (0.30 + 0.50 * red + 0.24 * orange + 0.14 * green - 0.18 * blue) * (1 - skin)
    s = clamp(s * (1 + boost * (1 - 0.6 * s if boost > 0 else 1)))  # 이미 진한 색은 덜 올린다
    v *= 1 - s * (0.10 * red * (1 - skin) + 0.15 * green + 0.33 * blue)  # 무채색에는 영향 없음
    r, g, b = colorsys.hsv_to_rgb((hue % 360) / 360, s, v)

    # 2. 톤: S커브 + 살짝 뜬 블랙 + 눌린 화이트
    r, g, b = (0.025 + 0.95 * mix(x, x * x * (3 - 2 * x), 0.52) for x in (r, g, b))

    # 3. 스플릿 톤: 섀도 녹색, 하이라이트 금색. 피부와 진한 빨강·파랑은 덜 물들여 색이 갈라지게 한다.
    y = luma((r, g, b))
    tint = (1 - 0.45 * skin) * (1 - s * max(0.70 * red, 0.45 * blue))
    shadow = (1 - smooth(0.0, 0.55, y)) * tint
    light = smooth(0.15, 0.85, y) * tint
    mid = 4 * y * (1 - y) * tint
    r *= mix(1.0, 0.67, shadow) * mix(1.0, 1.06, light)
    g *= mix(1.0, 1.09, shadow)
    b *= mix(1.0, 0.95, shadow) * mix(1.0, 0.67, light)
    r *= 1 + 0.12 * red * s * (1 - skin)
    return clamp(r - 0.022 * mid), clamp(g + 0.017 * mid), clamp(b - 0.014 * mid)


# 색 띠: (중심 색상, 폭, 색상 이동, 채도 변화, 밝기 변화). 색상은 도 단위.
# 스플릿 톤: 섀도/미드/하이라이트에 더하는 RGB. 아멜리에와 비슷한 강도로 맞춘다.
LOOKS = {
    # 형광등 녹색 공기, 청록 섀도, 네온 빨강과 노랑
    "ChungkingExpress": dict(
        contrast=0.45, black=0.034, white=0.970, saturation=1.10,
        bands=[(215, 75, -14, -0.48, 0.0), (120, 60, 26, -0.04, -0.08), (55, 30, -6, 0.12, 0.0),
               (0, 35, 0, 0.20, -0.05), (310, 45, 10, 0.06, 0.0)],
        shadow=(-0.075, 0.020, 0.042), mid=(-0.052, 0.034, -0.020), light=(0.004, 0.022, -0.150)),
    # 비 갠 여름의 청량함: 맑은 청록 하늘, 싱그러운 녹색, 깨끗한 흰색. 따뜻함은 햇빛과 피부에만 둔다.
    "CallMeByYourName": dict(
        contrast=0.28, black=0.052, white=0.990, saturation=1.10,
        bands=[(105, 60, -2, -0.22, 0.05), (215, 60, -10, -0.16, 0.05), (30, 40, 0, 0.08, 0.02)],
        shadow=(-0.060, 0.016, 0.044), mid=(-0.024, 0.030, 0.012), light=(0.012, 0.010, -0.034)),
    # 테크니컬러 원색, 남보라 섀도, 황금빛 하이라이트
    "LaLaLand": dict(
        contrast=0.32, black=0.026, white=0.985, saturation=1.13,
        bands=[(218, 65, -6, -0.42, 0.0), (300, 50, 0, 0.14, 0.0), (50, 30, -4, 0.16, 0.02),
               (120, 50, 16, -0.08, -0.04), (185, 35, 14, 0.0, 0.0)],
        shadow=(0.004, -0.024, 0.062), mid=(0.030, -0.020, 0.014), light=(0.030, -0.004, -0.115)),
    # 즉석 필름: 옅게 바랜 색, 녹황색이 도는 뿌연 그림자, 크림색 하이라이트, 물 빠진 하늘
    "InstantFilm": dict(
        contrast=0.12, black=0.052, white=0.975, saturation=0.82,
        bands=[(215, 70, -18, -0.18, 0.08), (120, 60, 8, -0.14, 0.05), (0, 40, 8, 0.08, 0.04), (40, 35, 0, 0.06, 0.03)],
        shadow=(-0.030, 0.034, 0.024), mid=(0.026, 0.012, -0.022), light=(0.026, 0.004, -0.092)),
}


def luma(rgb):
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]


def film_look(look):
    def apply(r, g, b):
        h, s, v = colorsys.rgb_to_hsv(r, g, b)
        hue = h * 360
        # 피부색(주황 계열, 중간 채도)은 색 이동과 틴트를 줄여 보호한다.
        skin = near(hue, 24, 34) * smooth(0.02, 0.26, s) * (1 - smooth(0.55, 0.92, s))
        keep = 1 - 0.6 * skin

        shift = gain = lift = 0.0
        for center, width, d_hue, d_sat, d_val in look["bands"]:
            w = near(hue, center, width) * keep
            shift += w * d_hue
            gain += w * d_sat
            lift += w * d_val
        # 이미 진한 색일수록 채도를 덜 올려 네온·꽃·하늘이 뭉개지지 않게 한다.
        boost = look["saturation"] - 1 + gain
        s = clamp(s * (1 + boost * (1 - 0.7 * s if boost > 0 else 1)))
        v = clamp(v * (1 + s * lift))
        rgb = colorsys.hsv_to_rgb(((hue + shift) % 360) / 360, s, v)
        # 색을 옮기며 생긴 밝기 차이를 되돌려 하늘이 형광색으로 뜨거나 가라앉지 않게 한다.
        delta = 0.75 * (luma((r, g, b)) - luma(rgb))
        rgb = [clamp(x + delta) for x in rgb]

        rgb = [mix(look["black"], look["white"], mix(x, x * x * (3 - 2 * x), look["contrast"])) for x in rgb]
        y = luma(rgb)
        weights = (1 - y) ** 2 * smooth(-0.05, 0.12, y), 4 * y * (1 - y), y * y
        tints = look["shadow"], look["mid"], look["light"]
        return tuple(clamp(x + (1 - 0.6 * skin) * sum(w * t[c] for w, t in zip(weights, tints)))
                     for c, x in enumerate(rgb))
    return apply


FUNCTIONS = {"Amelie": amelie, **{name: film_look(look) for name, look in LOOKS.items()}}


def write_cube(path, title, fn):
    n = SIZE - 1
    with open(path, "w", newline="\n") as f:
        f.write(f'TITLE "{title}"\n')
        if title == "InstantFilm":
            f.write("# FILM INSTANT\n")  # film_engine.c가 즉석 필름용 번짐·부드러움을 쓰게 한다
        f.write(f"LUT_3D_SIZE {SIZE}\n")
        for b in range(SIZE):
            for g in range(SIZE):
                for r in range(SIZE):  # R이 가장 빠르게 변함
                    f.write("%.6f %.6f %.6f\n" % fn(r / n, g / n, b / n))


def write_preview(path, look):
    """위: 원본 / 아래: 적용 후. 색 견본, 그레이 램프, 색상환 띠."""
    patches = [(115, 82, 68), (194, 150, 130), (98, 122, 157), (87, 108, 67),
               (133, 128, 177), (103, 189, 170), (214, 126, 44), (80, 91, 166),
               (193, 90, 99), (94, 60, 108), (157, 188, 64), (224, 163, 46),
               (56, 61, 150), (70, 148, 73), (175, 54, 60), (231, 199, 31),
               (187, 86, 149), (8, 133, 161)]
    w = 900
    rows = []
    for fn in (lambda *c: c, look):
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
    folder = pathlib.Path(__file__).resolve().parent.parent / "LUT"
    for name, function in FUNCTIONS.items():
        write_cube(folder / f"{name}.cube", name, function)
        if len(sys.argv) > 1:
            write_preview(pathlib.Path(sys.argv[1]) / f"{name}.png", function)
