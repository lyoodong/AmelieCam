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


# 아멜리에 2의 색상 지도: (입력 색상, 출력 색상, 채도 배율). 색상은 도 단위.
# 모든 색을 빨강·노랑·초록으로 모은다. 파랑은 옅은 올리브로 가라앉고 보라는 색을 거의 잃는다.
AMELIE2_HUES = [(0, 2, 2.1), (30, 29, 1.25), (48, 46, 1.12), (70, 99, 1.30), (100, 130, 1.65), (130, 147, 1.60),
                (170, 160, 0.75), (220, 169, 0.34), (262, 179, 0.12), (290, 335, 0.12), (330, 350, 1.2), (360, 362, 2.1)]


def amelie2(r, g, b):
    """빨강과 초록의 보색 대비를 노란 공기가 감싸는, 영화 장면에 더 가까운 아멜리에."""
    h, s, v = colorsys.rgb_to_hsv(r, g, b)
    hue = h * 360
    red, green, blue = near(hue, 0, 45), near(hue, 115, 75), near(hue, 225, 75)
    # 피부색은 채도를 올리지 않아 얼굴이 붉어지지 않게 한다.
    skin = 0.95 * near(hue, 17, 45) * smooth(0.02, 0.22, s) * (1 - smooth(0.62, 0.86, s))

    # 1. 색상 지도: 색을 옮기며 생긴 밝기 차이를 되돌려 하늘이 형광색으로 뜨지 않게 한다.
    for (h0, to0, gain0), (h1, to1, gain1) in zip(AMELIE2_HUES, AMELIE2_HUES[1:]):
        if hue <= h1:
            t = (hue - h0) / (h1 - h0)
            target, gain = mix(to0, to1, t), mix(gain0, gain1, t)
            break
    gain = mix(gain, 1.0, skin)
    s = clamp(s * (gain if gain < 1 else 1 + (gain - 1) * (1 - 0.6 * s)))  # 이미 진한 색은 덜 올린다
    rgb = colorsys.hsv_to_rgb((target % 360) / 360, s, v)
    keep = luma((r, g, b)) * (1 - colorsys.rgb_to_hsv(r, g, b)[1] * (0.16 * green + 0.06 * blue))
    delta = 0.85 * (keep - luma(rgb)) * (1 - 0.75 * red)

    # 2. 톤: 진한 S커브
    rgb = [0.018 + 0.955 * mix(x, x * x * (3 - 2 * x), 0.56) for x in (clamp(x + delta) for x in rgb)]

    # 3. 노란 공기: 무채색일수록 강하게. 진한 빨강과 초록은 물들이지 않아 보색 대비를 지킨다.
    y = luma(rgb)
    tint = (1 - 0.35 * skin) * (1 - 0.8 * s * max(red, green))
    shadow, light = (1 - smooth(0.0, 0.55, y)) * tint, smooth(0.10, 0.80, y) * tint
    r = rgb[0] * mix(1, 0.78, shadow) * mix(1, 1.04, light) * (1 + 0.10 * red * s * (1 - skin))
    g = rgb[1] * mix(1, 1.04, shadow) * mix(1, 1.01, light)
    b = rgb[2] * mix(1, 0.55, shadow) * mix(1, 0.55, light)
    return clamp(r), clamp(g), clamp(b)


# 아멜리에 3의 색상 지도. 빨강에서 주황기를 빼고 갈색은 붉은 쪽으로, 파랑은 초록으로 더 남긴다.
AMELIE3_HUES = [(0, -7, 2.25), (30, 19, 1.50), (48, 42, 1.15), (70, 98, 1.30), (100, 128, 1.60), (130, 143, 1.55),
                (170, 152, 0.85), (220, 156, 0.45), (262, 165, 0.18), (290, 340, 0.18), (330, 349, 1.35), (360, 353, 2.25)]


def green_air(y):
    """섀도와 미드는 초록, 하이라이트는 금빛."""
    return (((1 - y) ** 2 * smooth(-0.05, 0.12, y), (-0.190, 0.040, -0.055)),
            (4 * y * (1 - y), (-0.092, 0.026, -0.066)), (y * y, (0.002, 0.006, -0.225)))


def amelie3(r, g, b, ember=0.0, hues=AMELIE3_HUES, air=green_air, guard=0.55):
    """누런 공기 대신 초록 공기를 깔아 빨강이 도드라지는 아멜리에. ember는 암부에 배는 붉은 기의 세기.

    air는 밝기마다 더하는 색, guard는 그 색으로부터 밝은 피부를 보호하는 정도.
    """
    h, s, v = colorsys.rgb_to_hsv(r, g, b)
    hue = h * 360
    red, green, blue = near(hue, 0, 45), near(hue, 115, 75), near(hue, 225, 75)
    # 밝은 피부만 보호하고, 나무 같은 어두운 갈색은 붉은 쪽으로 보낸다.
    skin = (0.95 * near(hue, 17, 45) * smooth(0.02, 0.22, s) * (1 - smooth(0.62, 0.86, s))
            * smooth(0.35, 0.70, v))
    # 어둡고 조금이라도 따뜻한 색. 검정에 가까우면 채도가 불안정해 얼룩이 지므로 낮춰 본다.
    ember *= (near(hue, 14, 80) * smooth(-0.05, 0.34, s * v / (v + 0.12))
              * smooth(0.0, 0.16, v) * (1 - smooth(0.25, 0.80, v)))

    # 1. 색상 지도: 색을 옮기며 생긴 밝기 차이를 되돌린다.
    for (h0, to0, gain0), (h1, to1, gain1) in zip(hues, hues[1:]):
        if hue <= h1:
            t = (hue - h0) / (h1 - h0)
            target, gain = mix(to0, to1, t), mix(gain0, gain1, t)
            break
    gain, target = mix(gain, 1.0, skin), mix(target, hue, 0.6 * skin)
    target = mix(target - 360 if target > 180 else target, 2, 0.5 * ember)
    boosted = clamp(s * (gain if gain < 1 else 1 + (gain - 1) * (1 - 0.6 * s)))  # 이미 진한 색은 덜 올린다
    boosted = clamp(boosted + 0.08 * ember * (1 - boosted))
    rgb = colorsys.hsv_to_rgb((target % 360) / 360, boosted, v)
    keep = luma((r, g, b)) * (1 - s * (0.16 * green + 0.06 * blue))
    delta = 0.85 * (keep - luma(rgb)) * (1 - 0.75 * red)

    # 2. 톤: 진한 S커브
    rgb = [0.020 + 0.955 * mix(x, x * x * (3 - 2 * x), 0.55) for x in (clamp(x + delta) for x in rgb)]

    # 3. 공기: 밝기마다 다른 색을 더한다. 빨강·주황과 피부, 진한 초록은 덜 물들인다.
    y = luma(rgb)
    warm = max(0.92 * near(hue, 14, 62) * smooth(0.22, 0.70, s) * smooth(0.05, 0.40, v), 0.85 * ember)
    tint = (1 - warm) * (1 - guard * skin) * (1 - 0.5 * s * green)
    r, g, b = (x + tint * sum(w * t[c] for w, t in air(y)) for c, x in enumerate(rgb))
    return clamp(r * (1 + 0.10 * red * s * (1 - skin)) + 0.018 * ember), clamp(g), clamp(b)


def amelie4(r, g, b):
    """아멜리에 3의 어두운 갈색에 붉은 기가 희미하게 배어 나온다."""
    return amelie3(r, g, b, ember=1.0)


# 아멜리에 5의 색상 지도. 초록의 채도를 올리는 폭과 파랑이 초록으로 남는 양을 아멜리에 3의 절반으로 줄인다.
AMELIE5_HUES = [(0, -7, 2.25), (30, 19, 1.50), (48, 43, 1.12), (70, 82, 1.06), (100, 112, 1.15), (130, 136, 1.18),
                (170, 160, 0.62), (220, 176, 0.28), (262, 190, 0.12), (290, 340, 0.18), (330, 349, 1.35), (360, 353, 2.25)]


def three_airs(y):
    """어두운 곳은 빨강, 중간은 옅은 초록, 밝은 곳은 누런색."""
    low, high = 1 - smooth(0.08, 0.42, y), smooth(0.46, 0.86, y)
    return ((low * smooth(-0.02, 0.10, y), (0.056, -0.030, -0.036)),
            (1 - low - high, (-0.066, 0.014, -0.074)), (high, (0.006, -0.004, -0.170)))


def amelie5(r, g, b):
    """초록을 절반으로 줄이고, 밝기를 셋으로 나눠 누런색·초록·빨강을 입힌 아멜리에."""
    return amelie3(r, g, b, ember=1.0, hues=AMELIE5_HUES, air=three_airs, guard=0.70)


# 색 띠: (중심 색상, 폭, 색상 이동, 채도 변화, 밝기 변화). 색상은 도 단위.
# 스플릿 톤: 섀도/미드/하이라이트에 더하는 RGB. 아멜리에와 비슷한 강도로 맞춘다.
LOOKS = {
    # 형광등 녹색 공기, 청록 섀도, 네온 빨강과 노랑
    "ChungkingExpress": dict(
        contrast=0.45, black=0.034, white=0.970, saturation=1.10,
        bands=[(215, 75, -14, -0.48, 0.0), (120, 60, 26, -0.04, -0.08), (55, 30, -6, 0.12, 0.0),
               (0, 35, 0, 0.20, -0.05), (310, 45, 10, 0.06, 0.0)],
        shadow=(-0.075, 0.020, 0.042), mid=(-0.052, 0.034, -0.020), light=(0.004, 0.022, -0.150)),
    # 틸 앤 오렌지: 청록 섀도와 하늘, 주황 하이라이트와 피부.
    # 엔진이 뒤에 더하는 누런빛(fade_mid)에 묻히지 않도록 섀도 틴트가 다른 룩보다 강하다.
    # 명암의 색 차이는 중경삼림과 첫 중경삼림 2의 중간이다.
    "ChungkingExpress2": dict(
        contrast=0.45, black=0.026, white=0.9725, saturation=1.10, warm=0.90,
        bands=[(215, 75, -19, -0.20, -0.06), (120, 60, 36, -0.26, -0.10), (55, 32, -16, 0.12, 0.0),
               (26, 34, -7, 0.34, 0.03), (0, 35, 4, 0.24, 0.0), (300, 50, 0, -0.30, 0.0)],
        shadow=(-0.2475, 0.085, 0.121), mid=(-0.066, 0.019, 0.006), light=(0.082, -0.013, -0.160)),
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
    # 보라와 노랑의 보색 대비: 보랏빛 섀도와 해 질 녘 하늘, 금색보다 맑은 노랑 하이라이트
    # 보라는 두 번 줄였다. 노랑보다 약하게 섀도에만 옅게 남긴다.
    "LaLaLand2": dict(
        contrast=0.36, black=0.024, white=0.985, saturation=1.10, warm=0.55, warm_hue=40,
        bands=[(220, 62, -9, -0.56, 0.01), (180, 35, 8, -0.12, 0.0), (285, 50, 0, -0.34, 0.0),
               (52, 32, 2, 0.42, 0.05), (30, 26, 3, 0.10, 0.0), (120, 55, 13, -0.17, -0.05), (0, 30, -2, 0.05, 0.0)],
        shadow=(-0.004, -0.024, 0.063), mid=(0.002, -0.012, 0.010), light=(0.027, 0.018, -0.175)),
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
        # 진한 빨강·주황은 틴트를 덜 받아 탁해지지 않게 한다. 검정에 가까우면 색상이 불안정해 얼룩이 지므로 뺀다.
        warm_look = look.get("warm", 0)
        warm = warm_look * near(hue, look.get("warm_hue", 25), 60) * smooth(0.25, 0.75, s) * smooth(0.05, 0.45, v)
        # 섀도 틴트가 강한 룩은 어두운 회색과 갈색의 경계가 갈라지지 않게 피부 보호도 어두운 곳에서 줄인다.
        guard = 0.6 * skin * (smooth(0.0, 0.5, v) if warm_look else 1)
        return tuple(clamp(x + (1 - guard) * (1 - warm) * sum(w * t[c] for w, t in zip(weights, tints)))
                     for c, x in enumerate(rgb))
    return apply


def lighter(look, contrast, black, white, amount=0.75, saturation=0.6):
    """look의 대비는 그대로 두고 색만 amount만큼 남긴다. saturation은 섞는 원본의 채도."""
    def apply(*rgb):
        plain = [mix(black, white, mix(x, x * x * (3 - 2 * x), contrast)) for x in rgb]
        # 룩의 색이 많이 남을 때는 원본 색을 그대로 섞으면 하늘의 진한 파랑이 되살아나므로 채도를 낮춰 섞는다.
        plain = [mix(luma(plain), x, saturation) for x in plain]
        return tuple(mix(a, b, amount) for a, b in zip(plain, look(*rgb)))
    return apply


def lighter_look(name):
    look = LOOKS[name]
    return lighter(film_look(look), look["contrast"], look["black"], look["white"])


def faint(look, contrast, black, white):
    """look의 색을 30%만 입힌다. 거의 원본 색이라 채도를 낮추면 물 빠진 사진이 되므로 그대로 섞는다."""
    return lighter(look, contrast, black, white, amount=0.30, saturation=1.0)


def chungking4(r, g, b, base=lighter_look("ChungkingExpress2")):
    """중경삼림 3의 밝은 곳에만 주황을 더 넣는다. 어두운 곳의 청록과 피부색은 그대로다."""
    h, s, _ = colorsys.rgb_to_hsv(r, g, b)
    hue = h * 360
    skin = near(hue, 24, 40) * smooth(0.02, 0.26, s) * (1 - smooth(0.55, 0.92, s))
    cool = near(hue, 200, 100) * smooth(0.05, 0.40, s)  # 하늘은 청록으로 남긴다
    out = base(r, g, b)
    w = smooth(0.42, 0.86, luma(out)) * (1 - 0.7 * skin) * (1 - 0.8 * cool)
    return tuple(clamp(x + w * t) for x, t in zip(out, (0.056, -0.036, -0.100)))


FUNCTIONS = {"Amelie": amelie, "Amelie2": amelie2, "Amelie3": amelie3, "Amelie4": amelie4,
             "Amelie5": amelie5,
             **{name: film_look(look) for name, look in LOOKS.items()},
             # 색이 덜 들어간 버전: 바로 앞 버전의 색을 75%만 입힌다.
             "Amelie6": lighter(amelie5, 0.55, 0.020, 0.975),
             "ChungkingExpress3": lighter_look("ChungkingExpress2"), "ChungkingExpress4": chungking4,
             "LaLaLand3": lighter_look("LaLaLand2")}
# 색이 옅은 버전: 바로 앞 버전의 색을 30%만 입힌다. 대비, 블랙, 화이트는 앞 버전과 같다.
FUNCTIONS.update({
    "Amelie7": faint(FUNCTIONS["Amelie6"], 0.55, 0.020, 0.975),
    "ChungkingExpress5": faint(FUNCTIONS["ChungkingExpress4"], 0.45, 0.026, 0.9725),
    "LaLaLand4": faint(FUNCTIONS["LaLaLand3"], 0.36, 0.024, 0.985)})


def write_cube(path, title, fn):
    n = SIZE - 1
    with open(path, "w", newline="\n") as f:
        f.write(f'TITLE "{title}"\nLUT_3D_SIZE {SIZE}\n')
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
