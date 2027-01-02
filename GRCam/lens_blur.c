#include "lens_blur.h"

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#include "engine_gpu.h"
#include "engine_shapes.h"
#include "half.h"

// gr_engine.c와 같은 이유로 곱셈-덧셈 융합을 끈다.
#pragma STDC FP_CONTRACT OFF

enum { WORK_SIZE = 1024, REACH_TILES = 2, EDGE_RADIUS = 6, SUBJECT_BAND = 8, FOCUS_RADIUS = 14,
    GAP_RADIUS = 8, SOLID_RADIUS = 4, DENSE_RADIUS = 8, SUM_BAND = 64 };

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
    blur_shape sizes;       // 위의 값 가운데 GPU가 읽는 것
    lb_point *focus;
    int32_t focus_count;
    float diopters, asked;  // 초점까지 거리의 역수, 부탁받은 흐림의 세기
    float *color;           // 축소한 선형 RGB
    float *depth, *circle;  // 다듬은 거리, 흐림 원의 반지름(축소 픽셀)
    // 모으기에서 읽는 값. 종류마다 따로 모으고, 사진 밖을 읽어도 되게 둘레에 0을 둘렀다.
    // 0~2는 축소한 RGB, 3~5는 위아래, 양옆과 평균 낸 RGB(먼 이웃은 다섯에 하나만 읽으므로 이것을 쓴다), 6은 거리, 7은 흐림 원이다.
    float *planes;
    gather_shape shape;
    float *guide, *inside;  // 사진의 밝기, 축소한 subject
    float *work[4];         // 준비하는 동안 쓰는 자리
    double *sums[6];        // 왼쪽 위부터 그 자리까지 더한 값. 둘레의 평균을 낼 때 쓴다. 각각 (gw+1)×(gh+1)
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
               uint8_t *dst, int32_t row_bytes, int32_t width, int32_t height, int32_t first, int32_t last) {
    for (int32_t row = first; row < last; row++) {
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

// 둘레 (2r+1)²의 평균은 세 패스에 나눠 낸다: 줄마다 왼쪽부터 더하고(sum_row), 위에서부터 더하고(sum_down), 네 귀퉁이로 평균을 낸다(mean_at).
static inline double *sum_line(const lb_job *j, int32_t field, int32_t y) { return j->sums[field] + (size_t)y * ((size_t)j->gw + 1); }

static void sum_row(const lb_job *j, int32_t field, int32_t y, const float *in) {
    double line = 0, *row = sum_line(j, field, y + 1);
    row[0] = 0;
    for (int32_t x = 0; x < j->gw; x++) {
        line += in[x];
        row[x + 1] = line;
    }
}

// 세로로 더하는 일은 가로로 SUM_BAND칸씩 나눈다.
static void sum_down(const lb_job *j, int32_t field, int32_t first, int32_t last) {
    const int32_t left = first * SUM_BAND, right = clampi(last * SUM_BAND, 0, j->gw + 1);
    memset(sum_line(j, field, 0) + left, 0, (size_t)(right - left) * sizeof(double));
    for (int32_t y = 1; y <= j->gh; y++) {
        const double *restrict above = sum_line(j, field, y - 1);
        double *restrict row = sum_line(j, field, y);
        for (int32_t x = left; x < right; x++) row[x] += above[x];
    }
}

typedef struct {
    const double *top, *bottom;
    int32_t rows, radius, width;
} mean_row;

static inline mean_row mean_of(const lb_job *j, int32_t field, int32_t y, int32_t radius) {
    const int32_t y0 = clampi(y - radius, 0, j->gh), y1 = clampi(y + radius + 1, 0, j->gh);
    return (mean_row){sum_line(j, field, y0), sum_line(j, field, y1), y1 - y0, radius, j->gw};
}

static inline float mean_at(const mean_row *m, int32_t x) {
    const int32_t x0 = clampi(x - m->radius, 0, m->width), x1 = clampi(x + m->radius + 1, 0, m->width);
    return (float)((m->bottom[x1] - m->top[x1] - m->bottom[x0] + m->top[x0]) / ((x1 - x0) * m->rows));
}

// 거리의 경계를 사진의 윤곽에 맞춘다(가이드 필터).
static void guide_sums(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const float *guide = j->guide + (size_t)y * j->gw, *depth = j->depth + (size_t)y * j->gw;
        float *restrict mixed = j->work[0] + (size_t)y * j->gw, *restrict square = j->work[1] + (size_t)y * j->gw;
        for (int32_t x = 0; x < j->gw; x++) {
            mixed[x] = guide[x] * depth[x];
            square[x] = guide[x] * guide[x];
        }
        sum_row(j, 0, y, guide);
        sum_row(j, 1, y, depth);
        sum_row(j, 2, y, mixed);
        sum_row(j, 3, y, square);
    }
}

static void guide_sums_down(lb_job *j, int32_t first, int32_t last) { for (int32_t i = 0; i < 4; i++) sum_down(j, i, first, last); }

static void guide_lines(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const mean_row g = mean_of(j, 0, y, EDGE_RADIUS), d = mean_of(j, 1, y, EDGE_RADIUS);
        const mean_row gd = mean_of(j, 2, y, EDGE_RADIUS), gg = mean_of(j, 3, y, EDGE_RADIUS);
        float *slopes = j->work[0] + (size_t)y * j->gw, *bases = j->work[1] + (size_t)y * j->gw;
        for (int32_t x = 0; x < j->gw; x++) {
            const float mean_g = mean_at(&g, x), mean_d = mean_at(&d, x);
            slopes[x] = (mean_at(&gd, x) - mean_g * mean_d) / (mean_at(&gg, x) - mean_g * mean_g + EDGE_DETAIL);
            bases[x] = mean_d - slopes[x] * mean_g;
        }
        sum_row(j, 4, y, slopes);
        sum_row(j, 5, y, bases);
    }
}

static void guide_lines_down(lb_job *j, int32_t first, int32_t last) { for (int32_t i = 4; i < 6; i++) sum_down(j, i, first, last); }

static void refine_depth(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const mean_row slopes = mean_of(j, 4, y, EDGE_RADIUS), bases = mean_of(j, 5, y, EDGE_RADIUS);
        for (int32_t x = 0; x < j->gw; x++) {
            const size_t i = (size_t)y * j->gw + x;
            j->slope[i] = mean_at(&slopes, x);
            j->base[i] = mean_at(&bases, x);
            j->depth[i] = j->slope[i] * j->guide[i] + j->base[i];
        }
    }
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

// 추정한 거리의 경계는 물체의 윤곽과 조금 어긋난다. 그대로 두면 배경이 물체 둘레에서만 선명하게 남거나 물체의 가장자리가 뭉개지므로,
// 윤곽 바깥의 띠에는 더 바깥에 있는 배경의 거리를, 안쪽의 띠에는 더 안에 있는 물체의 거리를 넣는다.
// 물체의 안이라도 얼마나 흐릴지는 거리로만 정한다. 손과 그 아래의 키보드처럼 앞뒤로 떨어진 것이 한 물체로 묶이기도 한다.
static void subject_sums(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) sum_row(j, 0, y, j->inside + (size_t)y * j->gw);
}

static void subject_sums_down(lb_job *j, int32_t first, int32_t last) { sum_down(j, 0, first, last); }

static void outside_sums(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const mean_row subject = mean_of(j, 0, y, SUBJECT_BAND), deep = mean_of(j, 0, y, SUBJECT_BAND + EDGE_RADIUS);
        const float *depth = j->depth + (size_t)y * j->gw;
        float *near_subject = j->work[0] + (size_t)y * j->gw, *outside = j->work[1] + (size_t)y * j->gw, *within = j->work[2] + (size_t)y * j->gw;
        for (int32_t x = 0; x < j->gw; x++) {
            near_subject[x] = mean_at(&subject, x);
            outside[x] = near_subject[x] < 1e-4f ? 1 : 0;
            // 윤곽에서 깊이 들어간 곳일수록 크게 친다(16제곱). 팔처럼 가는 곳에서는 한가운데를 따른다.
            float trust = mean_at(&deep, x);
            for (int n = 0; n < 4; n++) trust *= trust;
            within[x] = j->inside[(size_t)y * j->gw + x] > 0.5f ? trust : 0;
        }
        sum_row(j, 1, y, outside);
        sum_row(j, 3, y, within);
        for (int32_t x = 0; x < j->gw; x++) {
            outside[x] *= depth[x];
            within[x] *= depth[x];
        }
        sum_row(j, 2, y, outside);
        sum_row(j, 4, y, within);
    }
}

static void outside_sums_down(lb_job *j, int32_t first, int32_t last) { for (int32_t i = 1; i < 5; i++) sum_down(j, i, first, last); }

static void clear_band(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const int32_t around = SUBJECT_BAND * 2 + 2;
        const mean_row weights[2] = {mean_of(j, 1, y, around), mean_of(j, 3, y, around)}, depths[2] = {mean_of(j, 2, y, around), mean_of(j, 4, y, around)};
        for (int32_t x = 0; x < j->gw; x++) {
            const size_t i = (size_t)y * j->gw + x;
            const int is_inside = j->inside[i] > 0.5f;
            if (j->work[0][i] < 1e-4f || j->work[0][i] > 1 - 1e-4f) continue;
            const float weight = mean_at(&weights[is_inside], x);
            if (weight < (is_inside ? 1e-5f : 0.02f)) continue;
            j->depth[i] = j->base[i] = mean_at(&depths[is_inside], x) / weight;
            j->slope[i] = 0;
        }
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

// 초점보다 가까운 것과 먼 것이 맞닿은 윤곽에서는 거리가 둘의 중간값이 되어, 초점이 맞은 것처럼 선명한 점이 남는다.
// 그런 곳에는 둘 가운데 더 비슷한 쪽의 거리를 넣는다. 초점이 맞은 넓은 면이 곁에 있으면 그대로 둔다.
// 먼저 앞뒤 GAP_RADIUS칸 안에서 가장 가까운 거리와 가장 먼 거리를 가로로 찾고, 이어서 세로로 찾는다.
static void extremes_across(lb_job *j, int32_t first, int32_t last) {
    const int32_t w = j->gw;
    for (int32_t y = first; y < last; y++) {
        const float *own = j->depth + (size_t)y * w;
        float *restrict high = j->work[0] + (size_t)y * w, *restrict low = j->work[1] + (size_t)y * w;
        memcpy(high, own, (size_t)w * sizeof(float));
        memcpy(low, own, (size_t)w * sizeof(float));
        for (int32_t k = -GAP_RADIUS; k <= GAP_RADIUS; k++) {
            const int32_t from = clampi(-k, 0, w), to = clampi(w - k, 0, w);
            for (int32_t x = from; x < to; x++) {
                high[x] = maxf(high[x], own[x + k]);
                low[x] = minf(low[x], own[x + k]);
            }
        }
    }
}

static void extremes_down(lb_job *j, int32_t first, int32_t last) {
    const int32_t w = j->gw;
    for (int32_t y = first; y < last; y++) {
        float *restrict high = j->work[2] + (size_t)y * w, *restrict low = j->work[3] + (size_t)y * w;
        memcpy(high, j->work[0] + (size_t)y * w, (size_t)w * sizeof(float));
        memcpy(low, j->work[1] + (size_t)y * w, (size_t)w * sizeof(float));
        for (int32_t k = clampi(y - GAP_RADIUS, 0, j->gh - 1); k <= clampi(y + GAP_RADIUS, 0, j->gh - 1); k++) {
            const float *near_row = j->work[0] + (size_t)k * w, *far_row = j->work[1] + (size_t)k * w;
            for (int32_t x = 0; x < w; x++) {
                high[x] = maxf(high[x], near_row[x]);
                low[x] = minf(low[x], far_row[x]);
            }
        }
    }
}

static void sharp_sums(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        float *line = j->work[0] + (size_t)y * j->gw;
        for (int32_t x = 0; x < j->gw; x++) line[x] = circle_at(j, j->depth[(size_t)y * j->gw + x]) < BLUR_FULL ? 1 : 0;
        sum_row(j, 0, y, line);
    }
}

static void solid_sums(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const mean_row sharp = mean_of(j, 0, y, SOLID_RADIUS);
        float *line = j->work[1] + (size_t)y * j->gw;
        for (int32_t x = 0; x < j->gw; x++) line[x] = mean_at(&sharp, x) > 0.999f ? 1 : 0;
        sum_row(j, 1, y, line);
    }
}

static void solid_sums_down(lb_job *j, int32_t first, int32_t last) { sum_down(j, 1, first, last); }

// 틈을 메우고 점마다 흐림 원의 크기를 정한다.
static void close_gaps(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        const mean_row solid = mean_of(j, 1, y, GAP_RADIUS + SOLID_RADIUS);
        for (int32_t x = 0; x < j->gw; x++) {
            const size_t i = (size_t)y * j->gw + x;
            const float near_depth = j->work[2][i], far_depth = j->work[3][i], depth = j->depth[i];
            if (near_depth > j->near_edge && far_depth < j->far_edge && j->inside[i] <= 0.5f && mean_at(&solid, x) <= 1e-6f &&
                circle_at(j, near_depth) >= BLUR_FULL && circle_at(j, far_depth) >= BLUR_FULL) {
                j->depth[i] = j->base[i] = near_depth - depth < depth - far_depth ? near_depth : far_depth;
                j->slope[i] = 0;
            }
            j->circle[i] = circle_at(j, j->depth[i]);
        }
    }
}

// 타일마다 가장 큰 흐림 원을 찾고, 이어서 둘레의 타일까지 살핀다.
static void find_largest(lb_job *j, int32_t first, int32_t last) {
    for (int32_t ty = first; ty < last; ty++) {
        float *largest = j->work[0] + (size_t)ty * j->tw;
        memset(largest, 0, (size_t)j->tw * sizeof(float));
        for (int32_t y = ty * TILE; y < clampi((ty + 1) * TILE, 0, j->gh); y++)
            for (int32_t x = 0; x < j->gw; x++) largest[x / TILE] = maxf(largest[x / TILE], j->circle[(size_t)y * j->gw + x]);
    }
}

static void find_reach(lb_job *j, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++)
        for (int32_t x = 0; x < j->tw; x++)
            for (int32_t ny = clampi(y - REACH_TILES, 0, j->th - 1); ny <= clampi(y + REACH_TILES, 0, j->th - 1); ny++)
                for (int32_t nx = clampi(x - REACH_TILES, 0, j->tw - 1); nx <= clampi(x + REACH_TILES, 0, j->tw - 1); nx++) {
                    float *reach = j->reach + (size_t)y * j->tw + x;
                    *reach = maxf(*reach, j->work[0][(size_t)ny * j->tw + nx]);
                }
}

// 사진의 (0, y) 자리
static inline float *plane_row(const lb_job *j, int32_t plane, int32_t y) {
    const gather_shape *s = &j->shape;
    return j->planes + (size_t)plane * s->plane_size + (size_t)(y + s->margin) * s->span + s->margin;
}

// 모으기에서 읽을 값을 펼쳐 놓는다.
// 다섯에 하나만 읽어도 빠지는 픽셀이 없게, 위아래와 양옆을 미리 똑같이 섞는다. 물체와 배경은 섞지 않는다.
static void spread_rows(lb_job *j, int32_t first, int32_t last) {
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

lb_job *lb_create(const uint16_t *src, int32_t width, int32_t height,
                  const float *depth, int32_t depth_width, int32_t depth_height, float strength, uint16_t *dst) {
    if (!src || !dst || !depth || width < 1 || height < 1 || width > 16384 || height > 16384 ||
        depth_width < 1 || depth_height < 1 || !(strength > 0 && strength <= 4)) return NULL;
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
    j->reach = calloc(tiles, sizeof(float));
    j->offsets = malloc((size_t)(2 * bound + 1) * (size_t)(2 * bound + 1) * sizeof(offset));
    // GPU가 바로 읽고 쓰는 것은 페이지 단위로 잡는다.
    const size_t plane = n * sizeof(float), planes = (size_t)j->shape.plane_size * 8 * sizeof(float);
    int ready = j->reach && j->offsets && (j->color = gpu_pages(plane * 3)) && (j->planes = gpu_pages(planes)) &&
        (j->blurred = gpu_pages(plane * 4)) && (j->depth = gpu_pages(plane)) && (j->circle = gpu_pages(plane)) &&
        (j->slope = gpu_pages(plane)) && (j->base = gpu_pages(plane)) && (j->guide = gpu_pages(plane)) && (j->inside = malloc(plane));
    for (int i = 0; i < 4; i++) ready = ready && (j->work[i] = malloc(plane));
    for (int i = 0; i < 6; i++) ready = ready && (j->sums[i] = malloc(((size_t)j->gw + 1) * ((size_t)j->gh + 1) * sizeof(double)));
    if (!ready) {
        lb_destroy(j);
        return NULL;
    }
    memset(j->planes, 0, planes);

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

int32_t lb_aim(lb_job *j, const lb_point *focus, int32_t focus_count, float diopters,
               const uint8_t *subject, int32_t subject_width, int32_t subject_height) {
    if (!focus || focus_count < 1 || (subject && (subject_width < 1 || subject_height < 1))) return 0;
    lb_point *points = malloc((size_t)focus_count * sizeof(lb_point));
    if (!points) return 0;
    memcpy(points, focus, (size_t)focus_count * sizeof(lb_point));
    free(j->focus);
    j->focus = points;
    j->focus_count = focus_count;
    j->diopters = diopters;
    j->subject = subject;
    j->subject_width = subject_width;
    j->subject_height = subject_height;
    return 1;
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
    for (int i = 0; i < 4; i++) free(job->work[i]);
    for (int i = 0; i < 6; i++) free(job->sums[i]);
    free(job);
}

// 사진과 거리를 축소한다.
static void shrink_rows(lb_job *j, int32_t first, int32_t last) {
    const float scale_x = (float)j->map_width / (float)j->width * (float)j->factor;
    const float scale_y = (float)j->map_height / (float)j->height * (float)j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        const position py = locate(gy, scale_y, j->map_height);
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
        }
    }
}

// 물체를 축소한다.
static void mark_subject(lb_job *j, int32_t first, int32_t last) {
    const float scale_x = (float)j->subject_width / (float)j->width * (float)j->factor;
    const float scale_y = (float)j->subject_height / (float)j->height * (float)j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        float *inside = j->inside + (size_t)gy * j->gw;
        if (!j->subject) {
            memset(inside, 0, (size_t)j->gw * sizeof(float));
            continue;
        }
        const position y = locate(gy, scale_y, j->subject_height);
        for (int32_t gx = 0; gx < j->gw; gx++) inside[gx] = subject_at(j, locate(gx, scale_x, j->subject_width), y);
    }
}

// 초점의 거리와 흐림의 세기를 정한다.
static void set_focus(lb_job *j, int32_t first, int32_t last) {
    (void)first;
    (void)last;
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
    if (j->subject) widen_focus(j);
}

// 둘레의 점들이 저마다의 흐림 원만큼 번져 온 빛을 모은다.
// 가로로 이어진 TILE개를 함께 계산한다. 점마다 더하는 순서가 같아서 하나씩 계산한 것과 결과가 같다.
// 조건을 따져 건너뛰지 않고 0을 더한다. 그래야 컴파일러가 한 번에 여러 개를 계산하는 명령으로 바꾼다.
static void gather_rows(lb_job *j, int32_t first, int32_t last) {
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
static void blend_rows(lb_job *j, int32_t first, int32_t last) {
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
            // 물체의 윤곽에서는 둘레의 가장 선명한 쪽을 따라, 축소한 거리보다 또렷하게 가른다.
            if (amount > 0 && j->subject)
                amount += (smooth(BLUR_SEEN, BLUR_FULL, around) - amount) *
                    subject_at(j, locate(x, (float)j->subject_width / (float)j->width, j->subject_width), my);
            amount = maxf(amount, front);
            for (int c = 0; c < 3; c++) {
                const float soft = sample(j->blurred + r0 * 4 + c, j->blurred + r1 * 4 + c, 4, px, py.f);
                out[c] = amount <= 0 ? in[c] : float_to_half(rgb[c] + (soft - rgb[c]) * amount);
            }
            out[3] = in[3];
        }
    }
}

// 패스의 순서와, 나눠 돌리는 단위
typedef enum { WHOLE, TILES, SMALL_ROWS, COLUMNS, ROWS } division;
typedef struct {
    void (*run)(lb_job *, int32_t first, int32_t last);
    division division;
    int needs_subject;
} blur_pass;
static const blur_pass PASSES[] = {
    {shrink_rows, SMALL_ROWS, 0},
    {guide_sums, SMALL_ROWS, 0}, {guide_sums_down, COLUMNS, 0}, {guide_lines, SMALL_ROWS, 0}, {guide_lines_down, COLUMNS, 0}, {refine_depth, SMALL_ROWS, 0},
    {mark_subject, SMALL_ROWS, 0}, {set_focus, WHOLE, 0},
    {subject_sums, SMALL_ROWS, 1}, {subject_sums_down, COLUMNS, 1}, {outside_sums, SMALL_ROWS, 1}, {outside_sums_down, COLUMNS, 1}, {clear_band, SMALL_ROWS, 1},
    {extremes_across, SMALL_ROWS, 0}, {extremes_down, SMALL_ROWS, 0}, {sharp_sums, SMALL_ROWS, 0}, {subject_sums_down, COLUMNS, 0},
    {solid_sums, SMALL_ROWS, 0}, {solid_sums_down, COLUMNS, 0}, {close_gaps, SMALL_ROWS, 0},
    {find_largest, TILES, 0}, {find_reach, TILES, 0}, {spread_rows, SMALL_ROWS, 0}, {gather_rows, SMALL_ROWS, 0}, {blend_rows, ROWS, 0}
};

int32_t lb_pass_count(void) { return sizeof PASSES / sizeof *PASSES; }

int32_t lb_aim_pass(void) {
    int32_t pass = 0;
    while (PASSES[pass].run != mark_subject) pass++;
    return pass;
}

int32_t lb_pass_rows(const lb_job *job, int32_t pass) {
    if (PASSES[pass].needs_subject && !job->subject) return 0;
    switch (PASSES[pass].division) {
    case WHOLE: return 1;
    case TILES: return job->th;
    case SMALL_ROWS: return job->gh;
    case COLUMNS: return job->gw / SUM_BAND + 1;
    default: return job->height;
    }
}

void lb_run(lb_job *job, int32_t pass, int32_t first, int32_t last) {
    if (first < last) PASSES[pass].run(job, first, last);
}

int32_t lb_gpu(lb_job *j, int32_t pass, gpu_step *steps) {
    const size_t plane = (size_t)j->gw * (size_t)j->gh * sizeof(float), photo = (size_t)j->width * (size_t)j->height * 8;
    // 물체가 없으면 읽지 않으므로 아무것이나 넣는다.
    const gpu_memory subject = j->subject ? (gpu_memory){j->subject, (size_t)j->subject_width * (size_t)j->subject_height} : (gpu_memory){&j->subject_width, sizeof(int32_t)};
    j->sizes = (blur_shape){j->width, j->height, j->factor, j->gw, j->gh, j->map_width, j->map_height, j->subject ? j->subject_width : 0, j->subject_height,
        j->highest, j->near_edge, j->far_edge, j->strength, j->radius};
    const gpu_memory sizes = {&j->sizes, sizeof j->sizes};
    if (PASSES[pass].run == shrink_rows) {
        *steps = (gpu_step){"blur_shrink", j->gw, j->gh, 6, {sizes, {j->src, photo}, {j->map, (size_t)j->map_width * (size_t)j->map_height * sizeof(float)},
            {j->color, plane * 3}, {j->guide, plane}, {j->depth, plane}}};
    } else if (PASSES[pass].run == gather_rows) {
        *steps = (gpu_step){"blur_gather", j->gw, j->gh, 5, {{&j->shape, sizeof j->shape}, {j->planes, (size_t)j->shape.plane_size * 8 * sizeof(float)},
            {j->reach, (size_t)j->tw * (size_t)j->th * sizeof(float)}, {j->offsets, (size_t)j->shape.offset_count * sizeof(offset)}, {j->blurred, plane * 4}}};
    } else if (PASSES[pass].run == blend_rows && gpu_can_write(j->dst)) {
        *steps = (gpu_step){"blur_blend", j->width, j->height, 8, {sizes, {j->src, photo}, {j->dst, photo}, {j->slope, plane}, {j->base, plane},
            {j->circle, plane}, {j->blurred, plane * 4}, subject}};
    } else {
        return 0;
    }
    return 1;
}
