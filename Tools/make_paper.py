"""앱 배경에 얹는 종이 무늬(이음매 없이 반복되는 투명 PNG)를 만든다. 표준 라이브러리만 사용한다."""
import math
import pathlib
import random
import struct
import zlib

SIZE = 600  # 3배율에서 200pt
STRENGTH = 0.05  # 무늬의 평균적인 진하기(불투명도)
OUTPUT = pathlib.Path(__file__).parent.parent / "AmelieCam/Assets.xcassets/Paper.imageset/Paper.png"


def blurred(field, radius):
    """가장자리가 반대쪽과 이어지는 상자 흐림(가로, 세로)."""
    for _ in range(2):
        rows = []
        for row in field:
            total = sum(row[i] for i in range(-radius, radius + 1))
            out = []
            for x in range(SIZE):
                out.append(total)
                total += row[(x + radius + 1) % SIZE] - row[x - radius]
            rows.append(out)
        field = [list(column) for column in zip(*rows)]
    return normalized(field)


def normalized(field):
    values = [v for row in field for v in row]
    mean = sum(values) / len(values)
    deviation = math.sqrt(sum((v - mean) ** 2 for v in values) / len(values))
    return [[(v - mean) / deviation for v in row] for row in field]


def main():
    rng = random.Random(7)
    noise = [[[rng.gauss(0, 1) for _ in range(SIZE)] for _ in range(SIZE)] for _ in range(2)]
    # 고운 입자에 섬유가 뭉친 듯한 옅은 얼룩을 섞는다.
    fine, coarse = blurred(noise[0], 1), blurred(noise[1], 5)
    shade = normalized([[a + 0.45 * b for a, b in zip(*rows)] for rows in zip(fine, coarse)])
    raw = bytearray()
    for row in shade:
        raw.append(0)
        for value in row:
            alpha = min(1.0, abs(value) * STRENGTH)
            raw += bytes((255 if value > 0 else 0, round(alpha * 255)))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", SIZE, SIZE, 8, 4, 0, 0, 0))
                       + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b""))


if __name__ == "__main__":
    main()
