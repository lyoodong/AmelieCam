#!/usr/bin/env python3
"""리코 GR의 기본 색(스탠다드) 밝기 곡선을 재서 GRCam/gr_curve.h로 저장한다.

GR의 DNG에는 센서 값과 카메라가 만든 JPEG이 함께 들어 있다. 같은 자리의 두 값을 견주면
"빛의 양 → 화면의 값" 곡선이 그대로 나온다. 재는 데 쓴 파일(CC0)은 저장소에 넣지 않는다.
  https://raw.pixls.us/data/Ricoh/GR%20III/R0000357.DNG   (컬러)
  https://raw.pixls.us/data/Ricoh/GR%20IIIx/R0001005.DNG  (흑백 모드라 밝기만 쓴다)

사용법: python3 Tools/make_curve.py GR3.DNG GR3x.DNG   (numpy, scipy, pillow, rawpy 필요)
"""
import io
import pathlib
import re
import sys

import numpy as np
import rawpy
from PIL import Image
from scipy.optimize import least_squares

KNOTS = 257  # 빛의 양의 제곱근을 0~1로 고르게 나눈 점의 수. 어두운 쪽이 촘촘하다.
BLOCK = 16   # 이만큼씩 묶어 평균을 견준다. 미세한 어긋남과 선명도 보정의 영향을 없앤다.


def decode(v):
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)


def encode(v):
    v = np.maximum(v, 0)
    return np.where(v <= 0.0031308, v * 12.92, 1.055 * np.maximum(v, 1e-9) ** (1 / 2.4) - 0.055)


def camera_jpeg(path):
    data = pathlib.Path(path).read_bytes()
    for match in re.finditer(b"\xff\xd8\xff", data):
        try:
            image = Image.open(io.BytesIO(data[match.start():]))
            if image.width >= 6000:
                return np.asarray(image.convert("RGB")).astype(np.float32) / 255
        except OSError:
            pass
    sys.exit(f"{path}: 카메라 JPEG이 없습니다")


def scene(path):
    """센서 값을 화이트 밸런스와 색 행렬만 거쳐 선형 sRGB로. 센서가 가득 찬 값이 1이다."""
    with rawpy.imread(str(path)) as raw:
        linear = raw.postprocess(gamma=(1, 1), no_auto_bright=True, output_bps=16, use_camera_wb=True, user_flip=0,
                                 output_color=rawpy.ColorSpace.sRGB, adjust_maximum_thr=0)
    return linear[12:4012, 10:6010].astype(np.float32) / 65535


def blocks(image):
    h, w = image.shape[0] // BLOCK, image.shape[1] // BLOCK
    return image[:h * BLOCK, :w * BLOCK].reshape(h, BLOCK, w, BLOCK, 3)


def samples(path):
    x, c = blocks(scene(path)), blocks(camera_jpeg(path))
    h, w = x.shape[0], x.shape[2]
    yy, xx = np.mgrid[:h, :w]
    radius = ((xx - w / 2) ** 2 + (yy - h / 2) ** 2) / (w * w / 4 + h * h / 4)
    mean = x.mean((1, 3))
    good = (c.std((1, 3)).max(-1) < 0.05) & (mean.max(-1) < 0.97)  # 고른 곳만
    return mean[good], encode(decode(c).mean((1, 3)))[good], radius[good]


color, mono = samples(sys.argv[1]), samples(sys.argv[2])
gray = mono[0].max(-1) - mono[0].min(-1) < 0.2 * mono[0].max(-1)
mono = [part[gray] for part in mono]
rng = np.random.default_rng(1)
pick = [rng.choice(len(color[0]), 15000, False), rng.choice(len(mono[0]), 15000, False)]
nodes = np.linspace(0, 1, 40)


def lens(p, r):
    """JPEG에서 카메라가 주변부를 밝힌 만큼"""
    return 1 + p[0] * r + p[1] * r * r


def residuals(p):
    curve = np.r_[0, p[4:]]
    a = np.interp(np.sqrt(np.maximum(color[0][pick[0]], 0) * lens(p[0:2], color[2][pick[0]])[:, None]), nodes, curve) - color[1][pick[0]]
    y = (mono[0] @ [0.2126, 0.7152, 0.0722])[pick[1]] * lens(p[2:4], mono[2][pick[1]])
    b = np.interp(np.sqrt(np.maximum(y, 0)), nodes, curve) - mono[1][pick[1], 1]
    return np.r_[a.ravel(), 0.6 * b, 2.0 * np.diff(curve, 2)]


fit = least_squares(residuals, np.r_[0.4, 0.1, 0.4, 0.1, nodes[1:]], loss="soft_l1", f_scale=0.02, max_nfev=40)
curve = np.maximum.accumulate(np.clip(np.r_[0, fit.x[4:]], 0, 1))
x = np.sqrt(np.maximum(color[0], 0) * lens(fit.x[:2], color[2])[:, None])
error = np.abs(np.interp(x, nodes, curve) - color[1]) * 255
print(f"컬러 JPEG과의 차이(0~255): 평균 {error.mean():.2f}, 95%가 {np.percentile(error.max(1), 95):.1f} 이내")

from scipy.interpolate import PchipInterpolator
table = np.maximum.accumulate(np.clip(PchipInterpolator(nodes, curve)(np.linspace(0, 1, KNOTS)), 0, 1))
table[-1] = 1  # 센서가 가득 찬 곳은 흰색
out = pathlib.Path(__file__).resolve().parent.parent / "GRCam/gr_curve.h"
rows = [", ".join(f"{v:.5f}f" for v in table[i:i + 8]) for i in range(0, KNOTS, 8)]
out.write_text("// Tools/make_curve.py가 만든 파일. 직접 고치지 않는다.\n"
               "// 리코 GR 기본 색(스탠다드)의 밝기 곡선. 빛의 양의 제곱근 0~1을 고르게 나눈 점에서의 sRGB 값이다.\n"
               f"enum {{ CURVE_N = {KNOTS - 1} }};\nstatic const float CURVE[CURVE_N + 1] = {{\n    " + ",\n    ".join(rows) + ",\n};\n",
               encoding="utf-8")
print("빛의 양 → 화면:", ", ".join(f"{v:g}→{np.interp(v ** 0.5, np.linspace(0, 1, KNOTS), table) * 255:.0f}"
                                for v in (0.002, 0.004, 0.008, 0.0156, 0.0313, 0.0625, 0.125, 0.18, 0.25, 0.5, 0.75, 0.9, 1)))
