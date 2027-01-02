#include "frame_match.h"

#include <stdlib.h>
#include <string.h>

// gr_engine.c와 같은 이유로 곱셈-덧셈 융합을 끈다.
#pragma STDC FP_CONTRACT OFF

enum { LEVELS = 3, NEIGHBORS = 7, TRIES = 12, ACROSS = 8, DOWN = 6 };
static const float FLAT = 4e-4f;  // 밝기가 이만큼도 흩어지지 않은 곳은 무늬가 없는 곳으로 보고 키우지 않는다
static const float APART = 0.5f;  // 이보다 다른 점은 움직인 것으로 보고 덜 믿는다
static const double PLAIN = 0.15; // 무늬가 이보다 적은 칸은 견주지 않는다

typedef struct {
    int32_t width, height;
    float *photo, *frame; // 둘레의 평균을 빼고 흩어진 정도로 나눈 그림
} level;

static inline int32_t clampi(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline double size_of(double v) { return v < 0 ? -v : v; }

// 둘레의 평균과 흩어진 정도를 맞춰, 밝기와 대비가 다른 두 그림을 견줄 수 있게 한다.
static int even_out(const float *in, float *out, int32_t w, int32_t h) {
    const size_t span = (size_t)w + 1;
    double *sums = calloc(span * ((size_t)h + 1) * 2, sizeof(double)), *squares = sums + span * ((size_t)h + 1);
    if (!sums) return 0;
    for (int32_t y = 0; y < h; y++) {
        double sum = 0, square = 0;
        for (int32_t x = 0; x < w; x++) {
            const double v = in[y * w + x];
            sum += v;
            square += v * v;
            sums[(size_t)(y + 1) * span + x + 1] = sums[(size_t)y * span + x + 1] + sum;
            squares[(size_t)(y + 1) * span + x + 1] = squares[(size_t)y * span + x + 1] + square;
        }
    }
    for (int32_t y = 0; y < h; y++)
        for (int32_t x = 0; x < w; x++) {
            const int32_t x0 = clampi(x - NEIGHBORS, 0, w), x1 = clampi(x + NEIGHBORS + 1, 0, w);
            const size_t top = (size_t)clampi(y - NEIGHBORS, 0, h), bottom = (size_t)clampi(y + NEIGHBORS + 1, 0, h);
            const size_t a = top * span + (size_t)x0, b = top * span + (size_t)x1, c = bottom * span + (size_t)x0, d = bottom * span + (size_t)x1;
            const double count = (double)(x1 - x0) * (double)(bottom - top), mean = (sums[d] - sums[b] - sums[c] + sums[a]) / count;
            const double spread = (squares[d] - squares[b] - squares[c] + squares[a]) / count - mean * mean;
            out[y * w + x] = (float)((in[y * w + x] - mean) / __builtin_sqrt((spread > 0 ? spread : 0) + FLAT));
        }
    free(sums);
    return 1;
}

static void halve(const float *in, float *out, int32_t w, int32_t h) {
    for (int32_t y = 0; y < h / 2; y++)
        for (int32_t x = 0; x < w / 2; x++) {
            const float *p = in + 2 * y * w + 2 * x;
            out[y * (w / 2) + x] = (p[0] + p[1] + p[w] + p[w + 1]) / 4;
        }
}

// 그림 밖이면 0을 돌려준다.
static inline int sample(const float *in, int32_t w, int32_t h, float x, float y, float *out) {
    if (!(x >= 0 && y >= 0 && x < (float)(w - 1) && y < (float)(h - 1))) return 0;
    const int32_t i = (int32_t)x, k = (int32_t)y;
    const float fx = x - (float)i, fy = y - (float)k, *p = in + k * w + i;
    const float a = p[0] + (p[1] - p[0]) * fx, b = p[w] + (p[w + 1] - p[w]) * fx;
    *out = a + (b - a) * fy;
    return 1;
}

// 여섯 개의 일차방정식을 푼다. 풀 수 없으면 0을 돌려준다.
static int solve(double a[6][7]) {
    for (int i = 0; i < 6; i++) {
        int best = i;
        for (int r = i + 1; r < 6; r++) if (size_of(a[r][i]) > size_of(a[best][i])) best = r;
        if (size_of(a[best][i]) < 1e-9) return 0;
        for (int c = 0; c < 7; c++) {
            const double v = a[i][c];
            a[i][c] = a[best][c];
            a[best][c] = v;
        }
        for (int r = 0; r < 6; r++) {
            if (r == i) continue;
            const double share = a[r][i] / a[i][i];
            for (int c = i; c < 7; c++) a[r][c] -= share * a[i][c];
        }
    }
    for (int i = 0; i < 6; i++) a[i][6] /= a[i][i];
    return 1;
}

// 사진의 (x, y)가 촬영 화면의 어디인지. 한가운데가 원점인 픽셀 좌표로 x' = x + p[0]x + p[1]y + p[2], y' = y + p[3]x + p[4]y + p[5]이다.
typedef struct {
    double p[6];
} motion;

static inline void place(const motion *m, const level *l, int32_t x, int32_t y, float *u, float *v) {
    const double cx = (l->width - 1) * 0.5, cy = (l->height - 1) * 0.5, dx = x - cx, dy = y - cy;
    *u = (float)(x + m->p[0] * dx + m->p[1] * dy + m->p[2]);
    *v = (float)(y + m->p[3] * dx + m->p[4] * dy + m->p[5]);
}

// 먼저 가장 작은 그림에서 옮겨 보며 대강의 자리를 찾는다.
static void search(const level *l, motion *m) {
    const int32_t w = l->width, h = l->height, far = (w > h ? w : h) / 6;
    double best = -1e9;
    for (int32_t dy = -far; dy <= far; dy++)
        for (int32_t dx = -far; dx <= far; dx++) {
            const int32_t x0 = clampi(-dx, 0, w), x1 = clampi(w - dx, 0, w), y0 = clampi(-dy, 0, h), y1 = clampi(h - dy, 0, h);
            double sum = 0;
            for (int32_t y = y0; y < y1; y++)
                for (int32_t x = x0; x < x1; x++) sum += (double)l->photo[y * w + x] * l->frame[(y + dy) * w + x + dx];
            sum /= (double)((x1 - x0) * (y1 - y0));
            if (sum > best) {
                best = sum;
                m->p[2] = dx;
                m->p[5] = dy;
            }
        }
}

// 기울기를 따라 조금씩 옮겨 꼭 맞춘다. 이동, 회전, 크기 변화까지 찾는다.
static int refine(const level *l, motion *m) {
    const int32_t w = l->width, h = l->height;
    const size_t n = (size_t)w * (size_t)h;
    float *slope_x = malloc(n * 2 * sizeof(float)), *slope_y = slope_x + n;
    if (!slope_x) return 0;
    for (int32_t y = 0; y < h; y++)
        for (int32_t x = 0; x < w; x++) {
            slope_x[y * w + x] = (l->frame[y * w + clampi(x + 1, 0, w - 1)] - l->frame[y * w + clampi(x - 1, 0, w - 1)]) / 2;
            slope_y[y * w + x] = (l->frame[clampi(y + 1, 0, h - 1) * w + x] - l->frame[clampi(y - 1, 0, h - 1) * w + x]) / 2;
        }
    for (int tries = 0; tries < TRIES; tries++) {
        double a[6][7];
        memset(a, 0, sizeof a);
        for (int32_t y = 0; y < h; y++)
            for (int32_t x = 0; x < w; x++) {
                float u, v, value, sx, sy;
                place(m, l, x, y, &u, &v);
                if (!sample(l->frame, w, h, u, v, &value) || !sample(slope_x, w, h, u, v, &sx) || !sample(slope_y, w, h, u, v, &sy)) continue;
                const double dx = x - (w - 1) * 0.5, dy = y - (h - 1) * 0.5, rest = l->photo[y * w + x] - value;
                const double trust = size_of(rest) < APART ? 1 : APART / size_of(rest), terms[6] = {sx * dx, sx * dy, sx, sy * dx, sy * dy, sy};
                for (int r = 0; r < 6; r++) {
                    for (int c = r; c < 6; c++) a[r][c] += trust * terms[r] * terms[c];
                    a[r][6] += trust * terms[r] * rest;
                }
            }
        for (int r = 0; r < 6; r++) for (int c = 0; c < r; c++) a[r][c] = a[c][r];
        if (!solve(a)) break; // 무늬가 없는 그림이다
        double most = 0;
        for (int i = 0; i < 6; i++) {
            m->p[i] += a[i][6];
            const double moved = size_of(a[i][6]) * (i % 3 == 2 ? 1 : w * 0.5);
            most = moved > most ? moved : most;
        }
        if (most < 0.02) break;
    }
    free(slope_x);
    return 1;
}

// 맞춘 뒤 얼마나 같은지 잰다.
static void compare(const level *l, const motion *m, fm_match *match) {
    const int32_t w = l->width, h = l->height;
    double both[ACROSS * DOWN] = {0}, photo[ACROSS * DOWN] = {0}, frame[ACROSS * DOWN] = {0}, total[3] = {0, 0, 0};
    for (int32_t y = 0; y < h; y++)
        for (int32_t x = 0; x < w; x++) {
            float u, v, value;
            place(m, l, x, y, &u, &v);
            if (!sample(l->frame, w, h, u, v, &value)) continue;
            const double own = l->photo[y * w + x];
            const int32_t i = y * DOWN / h * ACROSS + x * ACROSS / w;
            both[i] += own * value;
            photo[i] += own * own;
            frame[i] += (double)value * value;
        }
    match->worst = 1;
    const double plain = (double)w * h / (ACROSS * DOWN) * PLAIN;
    for (int i = 0; i < ACROSS * DOWN; i++) {
        total[0] += both[i];
        total[1] += photo[i];
        total[2] += frame[i];
        if (photo[i] < plain && frame[i] < plain) continue;
        const float alike = (float)(both[i] / __builtin_sqrt(photo[i] * frame[i] + 1e-9));
        if (alike < match->worst) match->worst = alike;
    }
    match->alike = (float)(total[0] / __builtin_sqrt(total[1] * total[2] + 1e-9));
}

int32_t fm_find(const float *photo, const float *frame, int32_t width, int32_t height, fm_match *match) {
    level levels[LEVELS];
    // 그림 네 장씩: 줄인 사진, 줄인 촬영 화면, 고르게 한 사진, 고르게 한 촬영 화면
    const size_t n = (size_t)width * (size_t)height;
    float *memory = malloc(n * 4 * LEVELS * sizeof(float));
    int ready = memory && width >= 16 && height >= 16;
    for (int i = 0; ready && i < LEVELS; i++) {
        level *l = levels + i;
        float *own = memory + n * 4 * (size_t)i;
        *l = (level){width >> i, height >> i, own + n * 2, own + n * 3};
        if (i) {
            halve(own - n * 4, own, levels[i - 1].width, levels[i - 1].height);
            halve(own - n * 3, own + n, levels[i - 1].width, levels[i - 1].height);
        } else {
            memcpy(own, photo, n * sizeof(float));
            memcpy(own + n, frame, n * sizeof(float));
        }
        ready = even_out(own, l->photo, l->width, l->height) && even_out(own + n, l->frame, l->width, l->height);
    }
    motion m = {{0}};
    if (ready) search(levels + LEVELS - 1, &m);
    for (int i = LEVELS - 1; ready && i >= 0; i--) {
        ready = refine(levels + i, &m);
        if (i) {
            m.p[2] *= 2;
            m.p[5] *= 2;
        }
    }
    if (ready) {
        compare(levels, &m, match);
        // 0~1 좌표로 바꾼다.
        const double ratio = (double)height / width;
        const double scale[4] = {1 + m.p[0], m.p[1] * ratio, m.p[3] / ratio, 1 + m.p[4]};
        const double move[2] = {0.5 + m.p[2] / width - (scale[0] + scale[1]) * 0.5, 0.5 + m.p[5] / height - (scale[2] + scale[3]) * 0.5};
        const double map[6] = {scale[0], scale[1], move[0], scale[2], scale[3], move[1]};
        double most = 0;
        for (int i = 0; i < 6; i++) match->map[i] = (float)map[i];
        for (int i = 0; i < 4; i++) {
            const double x = i & 1, y = i >> 1;
            const double dx = size_of(map[0] * x + map[1] * y + map[2] - x), dy = size_of(map[3] * x + map[4] * y + map[5] - y);
            most = dx > most ? dx : most;
            most = dy > most ? dy : most;
        }
        match->shift = (float)most;
        ready = most < 1e9; // 숫자가 아니면 거짓이다
    }
    free(memory);
    return ready;
}

void fm_move(const float *depth, int32_t width, int32_t height, const fm_match *match, float *moved, int32_t first, int32_t last) {
    const float *m = match->map, w = (float)width, h = (float)height;
    for (int32_t y = first; y < last; y++) {
        const float v = ((float)y + 0.5f) / h;
        for (int32_t x = 0; x < width; x++) {
            const float u = ((float)x + 0.5f) / w;
            float px = (m[0] * u + m[1] * v + m[2]) * w - 0.5f, py = (m[3] * u + m[4] * v + m[5]) * h - 0.5f;
            px = px < 0 ? 0 : (px > w - 1 ? w - 1 : px);
            py = py < 0 ? 0 : (py > h - 1 ? h - 1 : py);
            const int32_t x0 = (int32_t)px, y0 = (int32_t)py, x1 = x0 + 1 < width ? x0 + 1 : x0, y1 = y0 + 1 < height ? y0 + 1 : y0;
            const float fx = px - (float)x0, fy = py - (float)y0, *r0 = depth + (size_t)y0 * width, *r1 = depth + (size_t)y1 * width;
            const float a = r0[x0] + (r0[x1] - r0[x0]) * fx, b = r1[x0] + (r1[x1] - r1[x0]) * fx;
            moved[(size_t)y * width + x] = a + (b - a) * fy;
        }
    }
}
