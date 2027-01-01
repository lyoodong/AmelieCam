#include "lens_blur.h"

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "engine_shapes.h"
#include "half.h"

// gr_engine.c와 같은 이유로 곱셈-덧셈 융합을 끈다.
#pragma STDC FP_CONTRACT OFF

enum { WORK_SIZE = 1024, REACH_TILES = 2, EDGE_RADIUS = 6, SUBJECT_BAND = 8, FOCUS_RADIUS = 14,
    GAP_RADIUS = 8, SOLID_RADIUS = 4, DENSE_RADIUS = 8, PASS_COUNT = 4, GATHER_PASS = 2,
    PAGE = 16384 };

static const float MAX_BLUR = 0.03f;    // 가장 큰 흐림 원의 반지름. 긴 변에 대한 비율
// strength가 1일 때, 거리의 역수가 1/m 벌어지면 커지는 흐림 원의 반지름. 긴 변에 대한 비율이고, 35mm f/1.0 렌즈와 같다.
static const float BLUR_PER_DIOPTER = 0.017f;
// 사진에서 가장 가까운 곳은 4m~25cm에 있다고 본다. 초점이 아주 멀면 초점 거리만으로 축척을 알 수 없다.
static const float NEAREST_MIN = 0.25f, NEAREST_MAX = 4;
static const float FAR_FOCUS = 0.1f;    // 가장 가까운 곳을 1로 본 거리의 역수
static const float SOFT_KNEE = 0.8f;    // 흐림이 시작되는 곳을 둥글린다(축소 픽셀). 초점에서 뚝 끊기지 않게 한다
static const float SUBJECT_DEPTH = 0.15f;  // 물체가 앞뒤로 길면 선명한 거리를 이만큼까지 넓힌다
static const float EDGE_DETAIL = 4e-4f; // 작을수록 거리의 경계가 사진의 윤곽을 바짝 따라간다
static const float BLUR_SEEN = 0.3f, BLUR_FULL = 1.4f; // 흐림 원이 이 사이일 때 선명한 원본에서 흐린 것으로 넘어간다
static const float GLINT = 0.75f;       // 하얗게 잘린 빛을 되살려 빛망울이 맺히게 하는 정도

static const float SAME_DEPTH = 0.04f;  // 거리가 이만큼 안에서 비슷하면 같은 물체로 본다

struct lb_job {
    const uint16_t *src;
    uint16_t *dst;
    int32_t width, height;
    int32_t factor, gw, gh; // 흐림을 계산하는 축소 배율과 크기
    float far_edge, near_edge, radius;
    float strength;         // 거리가 1 벌어질 때 커지는 흐림 원(축소 픽셀)
    const uint8_t *subject; // 초점이 맞은 물체. 없으면 NULL
    int32_t subject_width, subject_height;
    const float *map;       // 추정한 거리
    int32_t map_width, map_height;
    float highest;          // 추정한 거리에서 가장 큰 값
    lb_point *focus;
    int32_t focus_count;
    float diopters, asked;  // 초점까지 거리의 역수, 부탁받은 흐림의 세기
    float *color;           // 축소한 선형 RGB
    float *depth, *circle;  // 다듬은 거리, 흐림 원의 반지름(축소 픽셀)
    // 모으기에서 읽는 값. 종류마다 따로 모으고, 사진 밖을 읽어도 되게 둘레에 0을 둘렀다.
    // 0~2는 축소한 RGB, 3~5는 위아래, 양옆과 평균 낸 RGB(먼 이웃은 다섯에 하나만 읽으므로 이것을 쓴다), 6은 거리, 7은 흐림 원이다.
    float *planes;
    size_t planes_bytes, blurred_bytes;
    gather_shape shape;
    float *guide, *inside;  // 사진의 밝기, 축소한 subject
    float *work;            // 준비하는 동안 쓰는 자리
    double *sums;
    float *slope, *base;    // 거리 = slope × 밝기 + base. 원본 크기에서 거리의 경계를 다시 만든다
    float *blurred;         // 흐린 RGB와, 앞의 흐린 것이 덮은 정도
    float *reach;           // 타일 둘레에서 가장 큰 흐림 원
    int32_t tw, th;
    offset *offsets;
};

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline float minf(float a, float b) { return a < b ? a : b; }
static inline float maxf(float a, float b) { return a > b ? a : b; }
static inline int32_t clampi(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline float smooth(float lo, float hi, float v) {
    float t = clamp01((v - lo) / (hi - lo));
    return t * t * (3 - 2 * t);
}

// 눈에 보이는 밝기에 가깝게 제곱근을 쓴다. 제곱근은 IEEE 754가 결과를 고정한다.
static inline float brightness(const float *p) {
    return __builtin_sqrtf(clamp01(0.30f * p[0] + 0.59f * p[1] + 0.11f * p[2]));
}

static inline void load(const uint16_t *p, float *out) {
    for (int c = 0; c < 3; c++) out[c] = maxf(half_to_float(p[c]), 0);
}

// 하얗게 잘린 빛을 되살린다.
static inline float light(float v) {
    const float s = clamp01(v);
    return s / (1 + (1 - GLINT) * GLINT - GLINT * s);
}

static inline float unlight(float v) { return v * (1 + (1 - GLINT) * GLINT) / (1 + GLINT * v); }

void lb_shrink(const uint8_t *src, int32_t src_width, int32_t src_height,
               uint8_t *dst, int32_t row_bytes, int32_t width, int32_t height) {
    for (int32_t row = 0; row < height; row++) {
        int32_t y0 = (int32_t)((int64_t)row * src_height / height), y1 = (int32_t)((int64_t)(row + 1) * src_height / height);
        if (y1 <= y0) y1 = y0 + 1;
        uint8_t *out = dst + (size_t)row * (size_t)row_bytes;
        for (int32_t column = 0; column < width; column++, out += 4) {
            int32_t x0 = (int32_t)((int64_t)column * src_width / width), x1 = (int32_t)((int64_t)(column + 1) * src_width / width);
            if (x1 <= x0) x1 = x0 + 1;
            uint32_t sum[3] = {0, 0, 0}, count = (uint32_t)((x1 - x0) * (y1 - y0));
            for (int32_t sy = y0; sy < y1; sy++) {
                const uint8_t *p = src + ((size_t)sy * (size_t)src_width + (size_t)x0) * 4;
                for (int32_t sx = x0; sx < x1; sx++, p += 4) for (int c = 0; c < 3; c++) sum[c] += p[c];
            }
            for (int c = 0; c < 3; c++) out[2 - c] = (uint8_t)((sum[c] + count / 2) / count);
            out[3] = 255;
        }
    }
}

typedef struct {
    int32_t i0, i1;
    float f;
} position;

// 크기가 다른 면에서의 위치. 픽셀 중심 기준, 가장자리는 고정.
static inline position locate(int32_t v, float scale, int32_t size) {
    float p = ((float)v + 0.5f) * scale - 0.5f;
    p = p < 0 ? 0 : minf(p, (float)(size - 1));
    position r = {(int32_t)p, 0, 0};
    r.i1 = r.i0 + 1 < size ? r.i0 + 1 : r.i0;
    r.f = p - (float)r.i0;
    return r;
}

static inline float sample(const float *r0, const float *r1, int32_t stride, position x, float fy) {
    float a = r0[x.i0 * stride] + (r0[x.i1 * stride] - r0[x.i0 * stride]) * x.f;
    float b = r1[x.i0 * stride] + (r1[x.i1 * stride] - r1[x.i0 * stride]) * x.f;
    return a + (b - a) * fy;
}

// 초점이 맞은 물체에 속하는 정도 0~1
static inline float subject_at(const lb_job *j, position x, position y) {
    const uint8_t *r0 = j->subject + (size_t)y.i0 * j->subject_width, *r1 = j->subject + (size_t)y.i1 * j->subject_width;
    float a = (float)r0[x.i0] + ((float)r0[x.i1] - (float)r0[x.i0]) * x.f;
    float b = (float)r1[x.i0] + ((float)r1[x.i1] - (float)r1[x.i0]) * x.f;
    return (a + (b - a) * y.f) * (1.0f / 255);
}

// 둘레 (2r+1)²의 평균. sums는 (w+1)×(h+1).
static void box_mean(const float *in, float *out, double *sums, int32_t w, int32_t h, int32_t r) {
    size_t span = (size_t)w + 1;
    memset(sums, 0, span * sizeof(double));
    for (int32_t y = 0; y < h; y++) {
        double line = 0;
        double *row = sums + (size_t)(y + 1) * span;
        row[0] = 0;
        for (int32_t x = 0; x < w; x++) {
            line += in[(size_t)y * w + x];
            row[x + 1] = row[x + 1 - (int64_t)span] + line;
        }
    }
    for (int32_t y = 0; y < h; y++) {
        int32_t y0 = clampi(y - r, 0, h), y1 = clampi(y + r + 1, 0, h);
        const double *top = sums + (size_t)y0 * span, *bottom = sums + (size_t)y1 * span;
        for (int32_t x = 0; x < w; x++) {
            int32_t x0 = clampi(x - r, 0, w), x1 = clampi(x + r + 1, 0, w);
            out[(size_t)y * w + x] = (float)((bottom[x1] - top[x1] - bottom[x0] + top[x0]) / ((x1 - x0) * (y1 - y0)));
        }
    }
}

// 거리의 경계를 사진의 윤곽에 맞춘다(가이드 필터).
static void refine_depth(lb_job *j) {
    const int32_t w = j->gw, h = j->gh;
    const size_t n = (size_t)w * (size_t)h;
    const float *guide = j->guide;
    double *sums = j->sums;
    float *mean_g = j->work, *mean_d = mean_g + n, *mean_gd = mean_g + 2 * n, *mean_gg = mean_g + 3 * n, *product = mean_g + 4 * n;
    box_mean(guide, mean_g, sums, w, h, EDGE_RADIUS);
    box_mean(j->depth, mean_d, sums, w, h, EDGE_RADIUS);
    for (size_t i = 0; i < n; i++) product[i] = guide[i] * j->depth[i];
    box_mean(product, mean_gd, sums, w, h, EDGE_RADIUS);
    for (size_t i = 0; i < n; i++) product[i] = guide[i] * guide[i];
    box_mean(product, mean_gg, sums, w, h, EDGE_RADIUS);
    for (size_t i = 0; i < n; i++) {
        float slope = (mean_gd[i] - mean_g[i] * mean_d[i]) / (mean_gg[i] - mean_g[i] * mean_g[i] + EDGE_DETAIL);
        mean_gg[i] = slope;
        mean_gd[i] = mean_d[i] - slope * mean_g[i];
    }
    box_mean(mean_gg, j->slope, sums, w, h, EDGE_RADIUS);
    box_mean(mean_gd, j->base, sums, w, h, EDGE_RADIUS);
    for (size_t i = 0; i < n; i++) j->depth[i] = j->slope[i] * guide[i] + j->base[i];
}

static int ascending(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

// 초점을 맞출 곳 둘레의 가운데값
static float focus_depth(const lb_job *j, lb_point point) {
    enum { SIDE = 2 * FOCUS_RADIUS + 1 };
    float values[SIDE * SIDE];
    int32_t cx = clampi((int32_t)(clamp01(point.x) * (float)j->gw), 0, j->gw - 1);
    int32_t cy = clampi((int32_t)(clamp01(point.y) * (float)j->gh), 0, j->gh - 1), count = 0;
    for (int32_t y = -FOCUS_RADIUS; y <= FOCUS_RADIUS; y++)
        for (int32_t x = -FOCUS_RADIUS; x <= FOCUS_RADIUS; x++)
            values[count++] = j->depth[(size_t)clampi(cy + y, 0, j->gh - 1) * j->gw + clampi(cx + x, 0, j->gw - 1)];
    qsort(values, (size_t)count, sizeof(float), ascending);
    return values[count / 2];
}

// 초점에서 벗어난 만큼 흐림 원이 고르게 커진다. 시작은 둥글리고 끝은 radius로 서서히 눌린다.
static inline float circle_at(const lb_job *j, float depth) {
    float c = maxf(depth - j->near_edge, j->far_edge - depth) * j->strength;
    if (c <= 0) return 0;
    c = c * c / (c + SOFT_KNEE);
    const float t = c / j->radius;
    return c / __builtin_sqrtf(1 + t * t);
}

// 거리의 추정은 물체의 윤곽 밖으로 조금 번진다. 그대로 두면 배경이 물체 둘레에서만 선명하게 남으므로,
// 윤곽 바깥의 띠에는 더 바깥에 있는 배경의 거리를 넣는다.
static void clear_band(lb_job *j) {
    const int32_t w = j->gw, h = j->gh, reach = SUBJECT_BAND * 2 + 2;
    const size_t n = (size_t)w * (size_t)h;
    const float *subject = j->inside;
    double *sums = j->sums;
    float *near_subject = j->work, *weight = near_subject + n, *depth = near_subject + 2 * n;
    box_mean(subject, near_subject, sums, w, h, SUBJECT_BAND);
    for (size_t i = 0; i < n; i++) depth[i] = near_subject[i] < 1e-4f ? 1 : 0;
    box_mean(depth, weight, sums, w, h, reach);
    for (size_t i = 0; i < n; i++) depth[i] *= j->depth[i];
    box_mean(depth, depth, sums, w, h, reach);
    for (size_t i = 0; i < n; i++) {
        if (near_subject[i] < 1e-4f || subject[i] > 0.5f || weight[i] < 0.02f) continue;
        j->depth[i] = j->base[i] = depth[i] / weight[i];
        j->slope[i] = 0;
    }
}

// 물체의 앞뒤 끝까지 선명한 거리를 넓힌다. 물체만 선명하고 바로 옆 바닥은 흐린 어색함을 막는다.
static void widen_focus(lb_job *j) {
    enum { BINS = 256 };
    int32_t bins[BINS] = {0}, count = 0;
    const size_t n = (size_t)j->gw * (size_t)j->gh;
    for (size_t i = 0; i < n; i++) {
        if (j->inside[i] < 0.5f) continue;
        bins[(int32_t)(clamp01(j->depth[i]) * (BINS - 1) + 0.5f)]++;
        count++;
    }
    if (!count) return;
    // 가장자리에서 배경의 거리가 섞이므로 양 끝 5%는 뺀다.
    int32_t low = 0, high = BINS - 1;
    for (int32_t sum = bins[low]; sum <= count / 20; sum += bins[++low]) {}
    for (int32_t sum = bins[high]; sum <= count / 20; sum += bins[--high]) {}
    j->far_edge = minf(j->far_edge, maxf((float)low / (BINS - 1), j->far_edge - SUBJECT_DEPTH));
    j->near_edge = maxf(j->near_edge, minf((float)high / (BINS - 1), j->near_edge + SUBJECT_DEPTH));
}

// 가로나 세로 한 줄에서 앞뒤 radius칸 안의 가장 큰 값
static void widest(const float *in, float *out, int32_t w, int32_t h, int32_t radius, int vertical) {
    for (int32_t y = 0; y < h; y++) {
        const float *own = in + (size_t)y * w;
        float *restrict best = out + (size_t)y * w;
        memcpy(best, own, (size_t)w * sizeof(float));
        for (int32_t k = -radius; k <= radius; k++) {
            if (vertical && (y + k < 0 || y + k >= h)) continue;
            const float *other = vertical ? own + (ptrdiff_t)k * w : own;
            const int32_t shift = vertical ? 0 : k, first = clampi(-shift, 0, w), last = clampi(w - shift, 0, w);
            for (int32_t x = first; x < last; x++) best[x] = maxf(best[x], other[x + shift]);
        }
    }
}

// 초점보다 가까운 것과 먼 것이 맞닿은 윤곽에서는 거리가 둘의 중간값이 되어, 초점이 맞은 것처럼 선명한 점이 남는다.
// 그런 곳에는 둘 가운데 더 비슷한 쪽의 거리를 넣는다. 초점이 맞은 넓은 면이 곁에 있으면 그대로 둔다.
static void close_gaps(lb_job *j) {
    const int32_t w = j->gw, h = j->gh;
    const size_t n = (size_t)w * (size_t)h;
    float *nearest = j->work, *farthest = nearest + n, *solid = nearest + 2 * n, *line = nearest + 3 * n, *flipped = nearest + 4 * n;
    widest(j->depth, line, w, h, GAP_RADIUS, 0);
    widest(line, nearest, w, h, GAP_RADIUS, 1);
    for (size_t i = 0; i < n; i++) flipped[i] = -j->depth[i];
    widest(flipped, line, w, h, GAP_RADIUS, 0);
    widest(line, farthest, w, h, GAP_RADIUS, 1);
    for (size_t i = 0; i < n; i++) line[i] = circle_at(j, j->depth[i]) < BLUR_FULL ? 1 : 0;
    box_mean(line, solid, j->sums, w, h, SOLID_RADIUS);
    for (size_t i = 0; i < n; i++) line[i] = solid[i] > 0.999f ? 1 : 0;
    box_mean(line, solid, j->sums, w, h, GAP_RADIUS + SOLID_RADIUS);
    for (size_t i = 0; i < n; i++) {
        const float near_depth = nearest[i], far_depth = -farthest[i], depth = j->depth[i];
        if (solid[i] > 1e-6f || j->inside[i] > 0.5f || near_depth <= j->near_edge || far_depth >= j->far_edge ||
            circle_at(j, near_depth) < BLUR_FULL || circle_at(j, far_depth) < BLUR_FULL) continue;
        j->depth[i] = j->base[i] = near_depth - depth < depth - far_depth ? near_depth : far_depth;
        j->slope[i] = 0;
    }
}

// 사진의 (0, y) 자리
static inline float *plane_row(const lb_job *j, int32_t plane, int32_t y) {
    const gather_shape *s = &j->shape;
    return j->planes + (size_t)plane * s->plane_size + (size_t)(y + s->margin) * s->span + s->margin;
}

// 모으기에서 읽을 값을 펼쳐 놓는다.
// 다섯에 하나만 읽어도 빠지는 픽셀이 없게, 위아래와 양옆을 미리 똑같이 섞는다. 물체와 배경은 섞지 않는다.
static void spread_rows(const lb_job *j, int32_t first, int32_t last) {
    static const int32_t CROSS[5][2] = {{0, 0}, {1, 0}, {-1, 0}, {0, 1}, {0, -1}};
    for (int32_t y = first; y < last; y++) {
        float *out[8];
        for (int p = 0; p < 8; p++) out[p] = plane_row(j, p, y);
        for (int32_t x = 0; x < j->gw; x++) {
            const size_t i = (size_t)y * j->gw + x;
            float sum[3] = {0, 0, 0}, total = 0;
            for (int n = 0; n < 5; n++) {
                const size_t s = (size_t)clampi(y + CROSS[n][1], 0, j->gh - 1) * j->gw + clampi(x + CROSS[n][0], 0, j->gw - 1);
                const float apart = j->depth[s] - j->depth[i];
                if (apart > SAME_DEPTH || apart < -SAME_DEPTH) continue;
                for (int c = 0; c < 3; c++) sum[c] += j->color[s * 3 + c];
                total += 1;
            }
            for (int c = 0; c < 3; c++) {
                out[c][x] = j->color[i * 3 + c];
                out[3 + c][x] = sum[c] / total;
            }
            out[6][x] = j->depth[i];
            out[7][x] = j->circle[i];
        }
    }
}

static int by_length(const void *a, const void *b) {
    const offset *p = a, *q = b;
    if (p->length != q->length) return p->length < q->length ? -1 : 1;
    return p->y != q->y ? p->y - q->y : p->x - q->x; // 순서까지 고정해야 더한 결과가 같다
}

// GPU가 복사하지 않고 바로 읽을 수 있게 메모리를 페이지 단위로 잡는다.
static void *pages(size_t size, size_t *bytes) {
    *bytes = (size + PAGE - 1) / PAGE * PAGE;
    return aligned_alloc(PAGE, *bytes);
}

lb_job *lb_create(const uint16_t *src, int32_t width, int32_t height,
                  const float *depth, int32_t depth_width, int32_t depth_height,
                  const lb_point *focus, int32_t focus_count, float diopters, float strength,
                  const uint8_t *subject, int32_t subject_width, int32_t subject_height, uint16_t *dst) {
    if (!src || !dst || !depth || !focus || width < 1 || height < 1 || width > 16384 || height > 16384 ||
        depth_width < 1 || depth_height < 1 || focus_count < 1 || !(strength > 0 && strength <= 4) ||
        (subject && (subject_width < 1 || subject_height < 1))) return NULL;
    float lowest = depth[0], highest = depth[0];
    for (size_t i = 0; i < (size_t)depth_width * (size_t)depth_height; i++) {
        if (!(depth[i] > -1e30f && depth[i] < 1e30f)) return NULL; // 값이 깨졌으면 흐리지 않는다
        lowest = minf(lowest, depth[i]);
        highest = maxf(highest, depth[i]);
    }
    if (highest - lowest < 1e-6f || highest <= 0) return NULL;

    lb_job *j = calloc(1, sizeof *j);
    if (!j) return NULL;
    int32_t longer = width > height ? width : height;
    j->src = src;
    j->dst = dst;
    j->map = depth;
    j->map_width = depth_width;
    j->map_height = depth_height;
    j->highest = highest;
    j->subject = subject;
    j->subject_width = subject_width;
    j->subject_height = subject_height;
    j->focus_count = focus_count;
    j->diopters = diopters;
    j->asked = strength;
    j->width = width;
    j->height = height;
    j->factor = clampi((longer + WORK_SIZE / 2) / WORK_SIZE, 1, 16);
    j->gw = (width + j->factor - 1) / j->factor;
    j->gh = (height + j->factor - 1) / j->factor;
    j->tw = (j->gw + TILE - 1) / TILE;
    j->th = (j->gh + TILE - 1) / TILE;
    j->radius = minf(REACH_TILES * TILE - 1, MAX_BLUR * (float)(j->gw > j->gh ? j->gw : j->gh)); // 살펴보는 타일을 넘지 않는다
    const size_t n = (size_t)j->gw * (size_t)j->gh, tiles = (size_t)j->tw * (size_t)j->th;
    const int32_t bound = (int32_t)j->radius + 1;
    const int32_t span = j->tw * TILE + 2 * bound; // 타일을 통째로 계산하므로 오른쪽 끝의 타일도 다 담는다
    j->shape = (gather_shape){j->gw, j->gh, j->tw, span, bound, span * (j->gh + 2 * bound), 0};
    j->focus = malloc((size_t)focus_count * sizeof(lb_point));
    j->color = malloc(n * 3 * sizeof(float));
    j->planes = pages((size_t)j->shape.plane_size * 8 * sizeof(float), &j->planes_bytes);
    j->depth = malloc(n * sizeof(float));
    j->circle = malloc(n * sizeof(float));
    j->slope = malloc(n * sizeof(float));
    j->base = malloc(n * sizeof(float));
    j->blurred = pages(n * 4 * sizeof(float), &j->blurred_bytes);
    j->reach = calloc(tiles, sizeof(float));
    j->offsets = malloc((size_t)(2 * bound + 1) * (size_t)(2 * bound + 1) * sizeof(offset));
    j->guide = malloc(n * sizeof(float));
    j->inside = calloc(n, sizeof(float));
    j->work = malloc(n * 5 * sizeof(float));
    j->sums = malloc(((size_t)j->gw + 1) * ((size_t)j->gh + 1) * sizeof(double));
    if (!j->focus || !j->color || !j->planes || !j->depth || !j->circle || !j->slope || !j->base || !j->blurred || !j->reach ||
        !j->offsets || !j->guide || !j->inside || !j->work || !j->sums) {
        lb_destroy(j);
        return NULL;
    }
    memcpy(j->focus, focus, (size_t)focus_count * sizeof(lb_point));
    memset(j->planes, 0, j->planes_bytes);

    for (int32_t y = -bound; y <= bound; y++) {
        for (int32_t x = -bound; x <= bound; x++) {
            offset o = {x, y, __builtin_sqrtf((float)(x * x + y * y)), 1};
            if (o.length >= j->radius + 0.5f) continue;
            // 멀리서는 다섯에 하나만 읽는다. 평면을 십자 모양 다섯 점씩 빈틈없이 나누고, 묶음의 한가운데가 멀면 그 점만 읽는다.
            const int32_t place = ((x + 2 * y) % 5 + 5) % 5;
            const int32_t cx = x - (place == 1) + (place == 4), cy = y - (place == 2) + (place == 3);
            if (cx * cx + cy * cy >= DENSE_RADIUS * DENSE_RADIUS) {
                if (place) continue;
                o.area = 5;
            }
            j->offsets[j->shape.offset_count++] = o;
        }
    }
    qsort(j->offsets, (size_t)j->shape.offset_count, sizeof(offset), by_length);
    return j;
}

void lb_destroy(lb_job *job) {
    if (!job) return;
    free(job->focus);
    free(job->color);
    free(job->planes);
    free(job->depth);
    free(job->circle);
    free(job->slope);
    free(job->base);
    free(job->blurred);
    free(job->reach);
    free(job->offsets);
    free(job->guide);
    free(job->inside);
    free(job->work);
    free(job->sums);
    free(job);
}

int32_t lb_pass_count(void) { return PASS_COUNT; }

int32_t lb_gather_pass(void) { return GATHER_PASS; }

lb_gather lb_gather_data(lb_job *j) {
    return (lb_gather){j->gw, j->gh, {&j->shape, sizeof j->shape}, {j->planes, j->planes_bytes},
        {j->reach, (size_t)j->tw * (size_t)j->th * sizeof(float)}, {j->offsets, (size_t)j->shape.offset_count * sizeof(offset)},
        {j->blurred, j->blurred_bytes}};
}

int32_t lb_pass_rows(const lb_job *job, int32_t pass) {
    return pass == 0 || pass == GATHER_PASS ? job->gh : pass == 1 ? 1 : job->height;
}

// 사진과 거리, 물체를 축소한다.
static void shrink_rows(const lb_job *j, int32_t first, int32_t last) {
    const float scale_x = (float)j->map_width / (float)j->width * (float)j->factor;
    const float scale_y = (float)j->map_height / (float)j->height * (float)j->factor;
    const float subject_x = (float)j->subject_width / (float)j->width * (float)j->factor;
    const float subject_y = (float)j->subject_height / (float)j->height * (float)j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        const position py = locate(gy, scale_y, j->map_height), my = locate(gy, subject_y, j->subject_height);
        const int32_t y1 = clampi((gy + 1) * j->factor, 0, j->height);
        for (int32_t gx = 0; gx < j->gw; gx++) {
            const int32_t x1 = clampi((gx + 1) * j->factor, 0, j->width);
            const size_t i = (size_t)gy * j->gw + gx;
            float sum[4] = {0, 0, 0, 0};
            int32_t count = 0;
            for (int32_t y = gy * j->factor; y < y1; y++) {
                const uint16_t *p = j->src + ((size_t)y * j->width + gx * j->factor) * 4;
                for (int32_t x = gx * j->factor; x < x1; x++, p += 4, count++) {
                    float rgb[3];
                    load(p, rgb);
                    for (int c = 0; c < 3; c++) sum[c] += light(rgb[c]);
                    sum[3] += brightness(rgb);
                }
            }
            for (int c = 0; c < 3; c++) j->color[i * 3 + c] = sum[c] / (float)count;
            j->guide[i] = sum[3] / (float)count;
            float d = sample(j->map + (size_t)py.i0 * j->map_width, j->map + (size_t)py.i1 * j->map_width, 1,
                             locate(gx, scale_x, j->map_width), py.f);
            j->depth[i] = maxf(d, 0) / j->highest;
            if (j->subject) j->inside[i] = subject_at(j, locate(gx, subject_x, j->subject_width), my);
        }
    }
}

// 거리를 다듬고 점마다 흐림 원의 크기를 정한다.
static void measure(lb_job *j) {
    refine_depth(j);
    j->near_edge = j->far_edge = focus_depth(j, j->focus[0]);
    for (int32_t i = 1; i < j->focus_count; i++) {
        float d = focus_depth(j, j->focus[i]);
        j->near_edge = maxf(j->near_edge, d);
        j->far_edge = minf(j->far_edge, d);
    }
    // 초점의 거리를 알면 나머지의 실제 거리도 비율로 알 수 있다.
    // 하늘처럼 아주 먼 곳에 초점을 맞추면 0에 가까운 값으로 나누게 되어 렌즈의 작은 오차가 수십 배로 불어난다.
    // 초점이 FAR_FOCUS보다 멀수록 비율을 믿지 않고 NEAREST_MIN에 가깝게 둔다.
    const float nearest = maxf(j->diopters, 0) * j->near_edge / (j->near_edge * j->near_edge + FAR_FOCUS * FAR_FOCUS);
    j->strength = maxf(NEAREST_MIN, minf(NEAREST_MAX, nearest)) * BLUR_PER_DIOPTER * j->asked * (float)(j->gw > j->gh ? j->gw : j->gh);
    if (j->subject) {
        widen_focus(j);
        clear_band(j);
    }
    close_gaps(j);

    float *largest = j->work; // 타일마다 가장 큰 흐림 원
    memset(largest, 0, (size_t)j->tw * (size_t)j->th * sizeof(float));
    for (int32_t y = 0; y < j->gh; y++) {
        for (int32_t x = 0; x < j->gw; x++) {
            size_t i = (size_t)y * j->gw + x;
            float *tile = largest + (size_t)(y / TILE) * j->tw + x / TILE;
            j->circle[i] = circle_at(j, j->depth[i]) * (1 - j->inside[i]);
            *tile = maxf(*tile, j->circle[i]);
        }
    }
    for (int32_t y = 0; y < j->th; y++)
        for (int32_t x = 0; x < j->tw; x++)
            for (int32_t ny = clampi(y - REACH_TILES, 0, j->th - 1); ny <= clampi(y + REACH_TILES, 0, j->th - 1); ny++)
                for (int32_t nx = clampi(x - REACH_TILES, 0, j->tw - 1); nx <= clampi(x + REACH_TILES, 0, j->tw - 1); nx++) {
                    float *reach = j->reach + (size_t)y * j->tw + x;
                    *reach = maxf(*reach, largest[(size_t)ny * j->tw + nx]);
                }
    spread_rows(j, 0, j->gh);
}

// 둘레의 점들이 저마다의 흐림 원만큼 번져 온 빛을 모은다.
// 가로로 이어진 TILE개를 함께 계산한다. 점마다 더하는 순서가 같아서 하나씩 계산한 것과 결과가 같다.
// 조건을 따져 건너뛰지 않고 0을 더한다. 그래야 컴파일러가 한 번에 여러 개를 계산하는 명령으로 바꾼다.
static void gather_rows(const lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        for (int32_t tile = 0; tile < j->tw; tile++) {
            const int32_t left = tile * TILE;
            const float reach = j->reach[(size_t)(y / TILE) * j->tw + tile] + 0.5f;
            const float *depth = plane_row(j, 6, y) + left, *own = plane_row(j, 7, y) + left;
            float red[TILE] = {0}, green[TILE] = {0}, blue[TILE] = {0}, total[TILE] = {0}, front[TILE] = {0};
            for (int32_t k = 0; k < j->shape.offset_count && j->offsets[k].length < reach; k++) {
                const offset o = j->offsets[k];
                const ptrdiff_t step = (ptrdiff_t)o.y * j->shape.span + o.x;
                const float *color = plane_row(j, o.area > 1 ? 3 : 0, y) + left + step;
                const float *color_g = color + j->shape.plane_size, *color_b = color_g + j->shape.plane_size;
                const float *other = depth + step, *circles = own + step;
                for (int n = 0; n < TILE; n++) {
                    // 뒤에 있는 것은 앞의 선명한 것 위로 번지지 않는다.
                    const float behind = clamp01((depth[n] - other[n]) * 25 - 0.25f), wide = circles[n];
                    const float circle = wide > own[n] ? wide + (own[n] - wide) * behind : wide;
                    const float cover = clamp01(circle - o.length + 0.5f);
                    const float size = maxf(circle, 0.56f), weight = cover * o.area / (size * size);
                    red[n] += color[n] * weight;
                    green[n] += color_g[n] * weight;
                    blue[n] += color_b[n] * weight;
                    total[n] += weight;
                    front[n] += weight * clamp01((other[n] - depth[n]) * 25 - 0.25f);
                }
            }
            float *out = j->blurred + ((size_t)y * j->gw + left) * 4;
            const int32_t count = clampi(j->gw - left, 0, TILE);
            for (int32_t n = 0; n < count; n++, out += 4) {
                out[0] = unlight(red[n] / total[n]); // 자기 자신이 있어 total은 0이 아니다
                out[1] = unlight(green[n] / total[n]);
                out[2] = unlight(blue[n] / total[n]);
                out[3] = front[n] / total[n];
            }
        }
    }
}

// 원본 크기에서 거리의 경계를 다시 만들어, 선명한 원본 위에 흐린 것을 덮는다.
static void blend_rows(const lb_job *j, int32_t first, int32_t last) {
    const float scale = 1 / (float)j->factor;
    for (int32_t y = first; y < last; y++) {
        const position py = locate(y, scale, j->gh);
        const position my = locate(y, (float)j->subject_height / (float)j->height, j->subject_height);
        const size_t r0 = (size_t)py.i0 * j->gw, r1 = (size_t)py.i1 * j->gw;
        const uint16_t *in = j->src + (size_t)y * j->width * 4;
        uint16_t *out = j->dst + (size_t)y * j->width * 4;
        for (int32_t x = 0; x < j->width; x++, in += 4, out += 4) {
            const position px = locate(x, scale, j->gw);
            float rgb[3];
            load(in, rgb);
            const float depth = sample(j->slope + r0, j->slope + r1, 1, px, py.f) * brightness(rgb) +
                sample(j->base + r0, j->base + r1, 1, px, py.f);
            const float front = sample(j->blurred + r0 * 4 + 3, j->blurred + r1 * 4 + 3, 4, px, py.f);
            // 둘레의 축소 픽셀이 모두 흐리면 그 사이도 흐리다. 가까운 것과 먼 것 사이의 중간값에 속지 않는다.
            const float around = minf(minf(j->circle[r0 + px.i0], j->circle[r0 + px.i1]),
                                      minf(j->circle[r1 + px.i0], j->circle[r1 + px.i1]));
            const float circle = maxf(circle_at(j, depth), around);
            float amount = smooth(BLUR_SEEN, BLUR_FULL, circle);
            if (amount > 0 && j->subject)
                amount *= 1 - subject_at(j, locate(x, (float)j->subject_width / (float)j->width, j->subject_width), my);
            amount = maxf(amount, front);
            for (int c = 0; c < 3; c++) {
                const float soft = sample(j->blurred + r0 * 4 + c, j->blurred + r1 * 4 + c, 4, px, py.f);
                out[c] = amount <= 0 ? in[c] : float_to_half(rgb[c] + (soft - rgb[c]) * amount);
            }
            out[3] = in[3];
        }
    }
}

void lb_run(lb_job *job, int32_t pass, int32_t first, int32_t last) {
    if (pass == 0) shrink_rows(job, first, last);
    else if (pass == 1) measure(job);
    else if (pass == GATHER_PASS) gather_rows(job, first, last);
    else if (pass == 3) blend_rows(job, first, last);
}
