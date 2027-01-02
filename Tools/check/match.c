// frame_match.c를 검사한다. engine.py가 실행한다.
// 사용법: match <오른쪽으로 움직인 비율> <아래로> <회전(라디안에 가까운 작은 값)> <밝기> <물체가 움직인 비율>
// 출력: 실제와 가장 크게 어긋난 거리, 같은 정도, 가장 다른 칸, 옮긴 거리 지도의 가장 큰 오차, 나눠 옮겨도 같으면 1
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "frame_match.h"

enum { W = FM_LONG, H = FM_SHORT };

// 0~1 사이의 부드러운 무늬
static float grid[32][32];
static float pattern(float x, float y) {
    x = x * 20 + 5, y = y * 15 + 5;
    const int i = (int)x, k = (int)y;
    const float fx = x - (float)i, fy = y - (float)k;
    const float a = grid[k][i] + (grid[k][i + 1] - grid[k][i]) * fx, b = grid[k + 1][i] + (grid[k + 1][i + 1] - grid[k + 1][i]) * fx;
    return a + (b - a) * fy;
}

// 한가운데의 물체는 배경과 따로 움직인다.
static float scene(float x, float y, float moved) {
    const float u = x - 0.5f - moved, v = y - 0.5f;
    return u > -0.15f && u < 0.15f && v > -0.2f && v < 0.2f ? pattern(v + 0.5f, u + 0.5f) : pattern(x, y);
}

int main(int argc, char **argv) {
    if (argc < 6) return 2;
    const float dx = (float)atof(argv[1]), dy = (float)atof(argv[2]), turn = (float)atof(argv[3]), light = (float)atof(argv[4]), moved = (float)atof(argv[5]);
    srand(1);
    for (int i = 0; i < 32 * 32; i++) grid[i / 32][i % 32] = (float)(rand() % 1000) / 1000;
    static float photo[W * H], frame[W * H], depth[W * H], whole[W * H], parts[W * H];
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const float u = ((float)x + 0.5f) / W, v = ((float)y + 0.5f) / H;
            const int i = y * W + x;
            frame[i] = scene(u, v, 0);
            depth[i] = u + v;
            photo[i] = scene(u - turn * v + dx, v + turn * u + dy, moved) * light + 0.05f;
        }
    fm_match found;
    if (!fm_find(photo, frame, W, H, &found)) return 3;
    fm_move(depth, W, H, &found, whole, 0, H);
    for (int y = 0; y < H; y += 7) fm_move(depth, W, H, &found, parts, y, y + 7 < H ? y + 7 : H);
    float off = 0, wrong = 0;
    for (int y = 12; y < H - 12; y++)
        for (int x = 16; x < W - 16; x++) {
            const float u = ((float)x + 0.5f) / W, v = ((float)y + 0.5f) / H, tu = u - turn * v + dx, tv = v + turn * u + dy;
            const float eu = found.map[0] * u + found.map[1] * v + found.map[2] - tu, ev = found.map[3] * u + found.map[4] * v + found.map[5] - tv;
            const float e[3] = {eu < 0 ? -eu : eu, ev < 0 ? -ev : ev, whole[y * W + x] - tu - tv};
            off = e[0] > off ? e[0] : off;
            off = e[1] > off ? e[1] : off;
            const float w = e[2] < 0 ? -e[2] : e[2];
            wrong = w > wrong ? w : wrong;
        }
    printf("%.5f %.4f %.4f %.5f %d\n", off, found.alike, found.worst, wrong, memcmp(whole, parts, sizeof whole) == 0);
    return 0;
}
