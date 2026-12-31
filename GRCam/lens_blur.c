#include "lens_blur.h"

#include <stdlib.h>
#include <string.h>

#include "half.h"

// gr_engine.c와 같은 이유로 곱셈-덧셈 융합을 끈다.
#pragma STDC FP_CONTRACT OFF

enum { WORK_SIZE = 1024, TILE = 16, REACH_TILES = 2, EDGE_RADIUS = 6, SUBJECT_BAND = 8, FOCUS_RADIUS = 14,
    GAP_RADIUS = 8, SOLID_RADIUS = 4, DENSE_RADIUS = 8, PASS_COUNT = 2 };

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

typedef struct {
    int32_t x, y;
    float length, area; // area: 이 점 하나가 대신하는 픽셀 수
} offset;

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
    float *color;           // 축소한 선형 RGB
    float *coarse;          // 위아래, 양옆과 평균 낸 RGB. 먼 이웃은 다섯에 하나만 읽으므로 이것을 쓴다
    float *depth, *circle;  // 다듬은 거리, 흐림 원의 반지름(축소 픽셀)
    float *slope, *base;    // 거리 = slope × 밝기 + base. 원본 크기에서 거리의 경계를 다시 만든다
    float *blurred;         // 흐린 RGB와, 앞의 흐린 것이 덮은 정도
    float *reach;           // 타일 둘레에서 가장 큰 흐림 원
    int32_t tw, th;
    offset *offsets;
    int32_t offset_count;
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
static int refine_depth(lb_job *j, const float *guide) {
    const int32_t w = j->gw, h = j->gh;
    const size_t n = (size_t)w * (size_t)h;
    float *work = malloc(n * 5 * sizeof(float));
    double *sums = malloc(((size_t)w + 1) * ((size_t)h + 1) * sizeof(double));
    if (!work || !sums) {
        free(work);
        free(sums);
        return 0;
    }
    float *mean_g = work, *mean_d = work + n, *mean_gd = work + 2 * n, *mean_gg = work + 3 * n, *product = work + 4 * n;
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
    free(work);
    free(sums);
    return 1;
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
static int clear_band(lb_job *j, const float *subject) {
    const int32_t w = j->gw, h = j->gh, reach = SUBJECT_BAND * 2 + 2;
    const size_t n = (size_t)w * (size_t)h;
    float *work = malloc(n * 3 * sizeof(float));
    double *sums = malloc(((size_t)w + 1) * ((size_t)h + 1) * sizeof(double));
    if (work && sums) {
        float *near_subject = work, *weight = work + n, *depth = work + 2 * n;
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
    const int succeeded = work && sums;
    free(work);
    free(sums);
    return succeeded;
}

// 물체의 앞뒤 끝까지 선명한 거리를 넓힌다. 물체만 선명하고 바로 옆 바닥은 흐린 어색함을 막는다.
static void widen_focus(lb_job *j, const float *subject) {
    enum { BINS = 256 };
    int32_t bins[BINS] = {0}, count = 0;
    const size_t n = (size_t)j->gw * (size_t)j->gh;
    for (size_t i = 0; i < n; i++) {
        if (subject[i] < 0.5f) continue;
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
        for (int32_t x = 0; x < w; x++) {
            const int32_t at = vertical ? y : x, end = vertical ? h : w;
            const int32_t first = clampi(at - radius, 0, end - 1), last = clampi(at + radius, 0, end - 1);
            const size_t step = vertical ? (size_t)w : 1;
            const float *p = in + (vertical ? (size_t)x : (size_t)y * w) + (size_t)first * step;
            float best = *p;
            for (int32_t k = first; k < last; k++) best = maxf(best, *(p += step));
            out[(size_t)y * w + x] = best;
        }
    }
}

// 초점보다 가까운 것과 먼 것이 맞닿은 윤곽에서는 거리가 둘의 중간값이 되어, 초점이 맞은 것처럼 선명한 점이 남는다.
// 그런 곳에는 둘 가운데 더 비슷한 쪽의 거리를 넣는다. 초점이 맞은 넓은 면이 곁에 있으면 그대로 둔다.
static int close_gaps(lb_job *j, const float *subject) {
    const int32_t w = j->gw, h = j->gh;
    const size_t n = (size_t)w * (size_t)h;
    float *work = malloc(n * 5 * sizeof(float));
    double *sums = malloc(((size_t)w + 1) * ((size_t)h + 1) * sizeof(double));
    if (work && sums) {
        float *nearest = work, *farthest = work + n, *solid = work + 2 * n, *line = work + 3 * n, *flipped = work + 4 * n;
        widest(j->depth, line, w, h, GAP_RADIUS, 0);
        widest(line, nearest, w, h, GAP_RADIUS, 1);
        for (size_t i = 0; i < n; i++) flipped[i] = -j->depth[i];
        widest(flipped, line, w, h, GAP_RADIUS, 0);
        widest(line, farthest, w, h, GAP_RADIUS, 1);
        for (size_t i = 0; i < n; i++) line[i] = circle_at(j, j->depth[i]) < BLUR_FULL ? 1 : 0;
        box_mean(line, solid, sums, w, h, SOLID_RADIUS);
        for (size_t i = 0; i < n; i++) line[i] = solid[i] > 0.999f ? 1 : 0;
        box_mean(line, solid, sums, w, h, GAP_RADIUS + SOLID_RADIUS);
        for (size_t i = 0; i < n; i++) {
            const float near_depth = nearest[i], far_depth = -farthest[i], depth = j->depth[i];
            if (solid[i] > 1e-6f || subject[i] > 0.5f || near_depth <= j->near_edge || far_depth >= j->far_edge ||
                circle_at(j, near_depth) < BLUR_FULL || circle_at(j, far_depth) < BLUR_FULL) continue;
            j->depth[i] = j->base[i] = near_depth - depth < depth - far_depth ? near_depth : far_depth;
            j->slope[i] = 0;
        }
    }
    const int succeeded = work && sums;
    free(work);
    free(sums);
    return succeeded;
}

// 다섯에 하나만 읽어도 빠지는 픽셀이 없게, 위아래와 양옆을 미리 똑같이 섞는다. 물체와 배경은 섞지 않는다.
static void soften(lb_job *j) {
    static const int32_t CROSS[5][2] = {{0, 0}, {1, 0}, {-1, 0}, {0, 1}, {0, -1}};
    for (int32_t y = 0; y < j->gh; y++) {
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
            for (int c = 0; c < 3; c++) j->coarse[i * 3 + c] = sum[c] / total;
        }
    }
}

static int by_length(const void *a, const void *b) {
    const offset *p = a, *q = b;
    if (p->length != q->length) return p->length < q->length ? -1 : 1;
    return p->y != q->y ? p->y - q->y : p->x - q->x; // 순서까지 고정해야 더한 결과가 같다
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
    j->subject = subject;
    j->subject_width = subject_width;
    j->subject_height = subject_height;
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
    j->color = malloc(n * 3 * sizeof(float));
    j->coarse = malloc(n * 3 * sizeof(float));
    j->depth = malloc(n * sizeof(float));
    j->circle = malloc(n * sizeof(float));
    j->slope = malloc(n * sizeof(float));
    j->base = malloc(n * sizeof(float));
    j->blurred = malloc(n * 4 * sizeof(float));
    j->reach = calloc(tiles, sizeof(float));
    j->offsets = malloc((size_t)(2 * bound + 1) * (size_t)(2 * bound + 1) * sizeof(offset));
    float *guide = malloc(n * sizeof(float)), *largest = calloc(tiles, sizeof(float));
    float *inside = calloc(n, sizeof(float)); // 축소한 subject
    int ready = j->color && j->coarse && j->depth && j->circle && j->slope && j->base && j->blurred && j->reach && j->offsets &&
        guide && largest && inside;

    if (ready) {
        const float sx = (float)depth_width / (float)width * (float)j->factor;
        const float sy = (float)depth_height / (float)height * (float)j->factor;
        for (int32_t gy = 0; gy < j->gh; gy++) {
            const position py = locate(gy, sy, depth_height);
            const int32_t y1 = clampi((gy + 1) * j->factor, 0, height);
            for (int32_t gx = 0; gx < j->gw; gx++) {
                const int32_t x1 = clampi((gx + 1) * j->factor, 0, width);
                const size_t i = (size_t)gy * j->gw + gx;
                float sum[4] = {0, 0, 0, 0};
                int32_t count = 0;
                for (int32_t y = gy * j->factor; y < y1; y++) {
                    const uint16_t *p = src + ((size_t)y * width + gx * j->factor) * 4;
                    for (int32_t x = gx * j->factor; x < x1; x++, p += 4, count++) {
                        float rgb[3];
                        load(p, rgb);
                        for (int c = 0; c < 3; c++) sum[c] += light(rgb[c]);
                        sum[3] += brightness(rgb);
                    }
                }
                for (int c = 0; c < 3; c++) j->color[i * 3 + c] = sum[c] / (float)count;
                guide[i] = sum[3] / (float)count;
                float d = sample(depth + (size_t)py.i0 * depth_width, depth + (size_t)py.i1 * depth_width, 1,
                                 locate(gx, sx, depth_width), py.f);
                j->depth[i] = maxf(d, 0) / highest;
            }
        }
        ready = refine_depth(j, guide);
    }
    if (ready) {
        j->near_edge = j->far_edge = focus_depth(j, focus[0]);
        for (int32_t i = 1; i < focus_count; i++) {
            float d = focus_depth(j, focus[i]);
            j->near_edge = maxf(j->near_edge, d);
            j->far_edge = minf(j->far_edge, d);
        }
        // 초점의 거리를 알면 나머지의 실제 거리도 비율로 알 수 있다.
        // 하늘처럼 아주 먼 곳에 초점을 맞추면 0에 가까운 값으로 나누게 되어 렌즈의 작은 오차가 수십 배로 불어난다.
        // 초점이 FAR_FOCUS보다 멀수록 비율을 믿지 않고 NEAREST_MIN에 가깝게 둔다.
        const float nearest = maxf(diopters, 0) * j->near_edge / (j->near_edge * j->near_edge + FAR_FOCUS * FAR_FOCUS);
        j->strength = maxf(NEAREST_MIN, minf(NEAREST_MAX, nearest)) * BLUR_PER_DIOPTER * strength * (float)(j->gw > j->gh ? j->gw : j->gh);
        if (subject) {
            const float sx = (float)subject_width / (float)width * (float)j->factor;
            const float sy = (float)subject_height / (float)height * (float)j->factor;
            for (int32_t y = 0; y < j->gh; y++) {
                const position py = locate(y, sy, subject_height);
                for (int32_t x = 0; x < j->gw; x++)
                    inside[(size_t)y * j->gw + x] = subject_at(j, locate(x, sx, subject_width), py);
            }
            widen_focus(j, inside);
            ready = clear_band(j, inside);
        }
        ready = ready && close_gaps(j, inside);
        for (int32_t y = 0; y < j->gh; y++) {
            for (int32_t x = 0; x < j->gw; x++) {
                size_t i = (size_t)y * j->gw + x;
                float *tile = largest + (size_t)(y / TILE) * j->tw + x / TILE;
                j->circle[i] = circle_at(j, j->depth[i]) * (1 - inside[i]);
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
                j->offsets[j->offset_count++] = o;
            }
        }
        qsort(j->offsets, (size_t)j->offset_count, sizeof(offset), by_length);
        soften(j);
    }
    free(guide);
    free(largest);
    free(inside);
    if (ready) return j;
    lb_destroy(j);
    return NULL;
}

void lb_destroy(lb_job *job) {
    if (!job) return;
    free(job->color);
    free(job->coarse);
    free(job->depth);
    free(job->circle);
    free(job->slope);
    free(job->base);
    free(job->blurred);
    free(job->reach);
    free(job->offsets);
    free(job);
}

int32_t lb_pass_count(void) { return PASS_COUNT; }

int32_t lb_pass_rows(const lb_job *job, int32_t pass) { return pass == 0 ? job->gh : job->height; }

// 둘레의 점들이 저마다의 흐림 원만큼 번져 온 빛을 모은다.
static void gather_rows(const lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        for (int32_t x = 0; x < j->gw; x++) {
            const size_t i = (size_t)y * j->gw + x;
            const float own = j->circle[i], depth = j->depth[i];
            const float reach = j->reach[(size_t)(y / TILE) * j->tw + x / TILE] + 0.5f;
            float sum[3] = {0, 0, 0}, total = 0, front = 0;
            for (int32_t k = 0; k < j->offset_count && j->offsets[k].length < reach; k++) {
                const offset o = j->offsets[k];
                const int32_t sx = x + o.x, sy = y + o.y;
                if (sx < 0 || sy < 0 || sx >= j->gw || sy >= j->gh) continue;
                const size_t s = (size_t)sy * j->gw + sx;
                float circle = j->circle[s];
                // 뒤에 있는 것은 앞의 선명한 것 위로 번지지 않는다.
                const float behind = clamp01((depth - j->depth[s]) * 25 - 0.25f);
                if (circle > own) circle += (own - circle) * behind;
                const float cover = clamp01(circle - o.length + 0.5f);
                if (cover <= 0) continue;
                const float size = maxf(circle, 0.56f), weight = cover * o.area / (size * size);
                const float *color = (o.area > 1 ? j->coarse : j->color) + s * 3;
                for (int c = 0; c < 3; c++) sum[c] += color[c] * weight;
                total += weight;
                front += weight * clamp01((j->depth[s] - depth) * 25 - 0.25f);
            }
            float *out = j->blurred + i * 4;
            for (int c = 0; c < 3; c++) out[c] = unlight(sum[c] / total); // 자기 자신이 있어 total은 0이 아니다
            out[3] = front / total;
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

void lb_run(const lb_job *job, int32_t pass, int32_t first, int32_t last) {
    if (pass == 0) gather_rows(job, first, last);
    else if (pass == 1) blend_rows(job, first, last);
}
