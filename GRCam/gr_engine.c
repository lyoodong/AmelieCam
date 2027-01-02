#include "gr_engine.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "engine_gpu.h"
#include "engine_shapes.h"
#include "gr_curve.h"
#include "half.h"

// 곱셈-덧셈을 합쳐 계산하면 기기마다 끝자리가 달라진다.
#pragma STDC FP_CONTRACT OFF

// 0 줄이기, 1~2 조금 넓은 번짐, 3~4 넓은 번짐, 5~7 사진 전체로 번지는 빛, 8 현상
enum { PASS_COUNT = 9, WORK_SIZE = 1024, VEIL_SCALE = 8, GPU_ROWS = 256 };

// HDF: 렌즈로 들어온 빛의 일부가 얼마나 멀리 번지는지. 반지름(시그마)은 긴 변에 대한 비율이다.
// GR IIIx HDF로 같은 장면을 켜고 끄고 찍은 두 쌍에서, 무늬의 굵기마다 대비가 줄어든 비율과 그늘이 밝아진 정도를 재어 맞췄다.
static const float HDF_SIZE[4] = {0.0005f, 0.002f, 0.012f, 0.05f};
static const float HDF_PART[4] = {0.20f, 0.09f, 0.04f, 0.02f};
// 센서가 가득 차 잘린 빛은 실제로 더 밝았다. 번지게 할 때만 이만큼 더 밝다고 본다.
static const float CLIPPED_EXTRA = 1.5f;

// GR의 JPEG은 가는 디테일의 대비가 센서 값의 1.4~1.6배다.
static const float SHARPEN = 0.6f, SHARPEN_SIZE = 0.8f;
static const float SHARPEN_CORE = 0.006f; // 이보다 작은 차이는 노이즈로 보고 키우지 않는다

// 입자: 색 없이 밝기만 흔든다. 크기(시그마)도 긴 변에 대한 비율이라 어느 화각에서나 같은 굵기로 보인다.
static const float GRAIN_SIZE = 0.0003f, GRAIN_STRENGTH = 0.031f;

struct gr_job {
    const uint16_t *src;
    uint8_t *dst;
    int32_t width, height;
    gr_settings settings;
    int32_t factor, gw, gh, vw, vh; // 번짐을 계산하는 축소 배율과 크기, 가장 넓은 번짐의 크기
    float *planes[4]; // 줄인 사진, 임시, 조금 넓은 번짐, 넓은 번짐. 각각 gw×gh의 RGB
    float *veil[2]; // 가장 넓은 번짐과 임시. vw×vh의 RGB
    float *kernels[5]; // 번짐 네 가지와 선명도 보정
    int32_t radii[5];
    float *decoded; // 16비트 실수 → float
    struct grain *grain; // 입자 무늬
    // GPU로 계산할 때만 쓴다.
    uint32_t *noise; // 반올림을 흩뜨리는 난수. 줄마다 NOISE_STEP칸에 하나씩 적어 둔다
    float *strip;    // 현상하는 줄의 RGB와 밝기
    develop_shape shapes[GPU_STEP_LIMIT];
    spread_shape spreads[PASS_COUNT];
};

// 이어 붙일 수 있는 입자 무늬. 표준편차가 1이다.
struct grain {
    double sigma;
    float tile[GRAIN_TILE * GRAIN_TILE];
};

// 마지막에 쓴 입자 무늬. 만드는 데 7ms쯤 걸려서 다음 사진에 다시 쓴다.
static _Atomic(struct grain *) spare_grain;

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline float maxf(float a, float b) { return a > b ? a : b; }
static inline int32_t clampi(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline float smooth(float lo, float hi, float v) {
    const float t = clamp01((v - lo) / (hi - lo));
    return t * t * (3 - 2 * t);
}

// 표준 수학 라이브러리는 플랫폼마다 결과가 달라 직접 계산한다.
static double exponential(double x) {
    int32_t halvings = 0;
    for (; x < -0.5; halvings++) x *= 0.5;
    double term = 1, sum = 1;
    for (int i = 1; i < 18; i++) {
        term *= x / i;
        sum += term;
    }
    while (halvings--) sum *= sum;
    return sum;
}

static float *make_kernel(double sigma, int32_t *radius) {
    const int32_t r = (int32_t)(sigma * 3) + 1;
    float *k = malloc((size_t)(2 * r + 1) * sizeof(float));
    *radius = r;
    if (!k) return NULL;
    double sum = 0;
    for (int32_t i = -r; i <= r; i++) sum += exponential(-(double)(i * i) / (2 * sigma * sigma));
    for (int32_t i = -r; i <= r; i++) k[i + r] = (float)(exponential(-(double)(i * i) / (2 * sigma * sigma)) / sum);
    return k;
}

// 난수를 둥글게 흐려 격자 자국이 없는 입자 무늬를 만든다. 가장자리가 반대쪽과 이어진다.
static struct grain *make_grain(double sigma) {
    struct grain *spare = atomic_exchange(&spare_grain, NULL);
    if (spare && spare->sigma == sigma) return spare;
    free(spare);
    const int32_t n = GRAIN_TILE, mask = n - 1;
    int32_t r;
    struct grain *grain = gpu_pages(sizeof *grain);
    float *k = make_kernel(sigma, &r), *temp = malloc((size_t)n * n * sizeof(float));
    if (!k || !grain || !temp) {
        free(k);
        free(grain);
        free(temp);
        return NULL;
    }
    float *tile = grain->tile;
    grain->sigma = sigma;
    uint32_t state = 0x9E3779B9u;
    for (int32_t i = 0; i < n * n; i++) { // 고른 난수 넷을 더하면 정규분포에 가깝다
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        tile[i] = (float)((state & 255) + (state >> 8 & 255) + (state >> 16 & 255) + (state >> 24)) - 510;
    }
    for (int32_t y = 0; y < n; y++)
        for (int32_t x = 0; x < n; x++) {
            float sum = 0;
            for (int32_t i = -r; i <= r; i++) sum += k[i + r] * tile[y * n + ((x + i) & mask)];
            temp[y * n + x] = sum;
        }
    memset(tile, 0, (size_t)n * n * sizeof(float));
    for (int32_t y = 0; y < n; y++)
        for (int32_t i = -r; i <= r; i++) {
            const float *restrict from = temp + (size_t)((y + i) & mask) * n;
            float *restrict to = tile + (size_t)y * n;
            const float weight = k[i + r];
            for (int32_t x = 0; x < n; x++) to[x] += weight * from[x];
        }
    double power = 0;
    for (int32_t i = 0; i < n * n; i++) power += (double)tile[i] * tile[i];
    const float scale = 1 / __builtin_sqrtf((float)(power / (n * n)));
    for (int32_t i = 0; i < n * n; i++) tile[i] *= scale;
    free(k);
    free(temp);
    return grain;
}

static float *scratch(size_t count) {
    float *p = malloc(count * sizeof(float));
    if (!p) abort();
    return p;
}

// ---- 색 ----

// 빛의 양 → 화면의 값. 채널마다 똑같은 곡선을 쓰는 것이 GR 기본 색의 전부다.
static inline float tone(float v) {
    const float p = __builtin_sqrtf(clamp01(v)) * CURVE_N;
    int32_t i = (int32_t)p;
    if (i > CURVE_N - 1) i = CURVE_N - 1;
    return CURVE[i] + (CURVE[i + 1] - CURVE[i]) * (p - (float)i);
}

// 빛의 양 v(0 이상)를 현상할 밝기로 바꾼다. 어둡게 하거나 눌러 담아도 센서가 가득 찬 곳은 회색이 아니라 흰색으로 남긴다.
static inline float expose(float v, float gain, float shoulder) {
    const float raised = v * gain;
    if (shoulder <= 0 && gain >= 1) return raised;
    const float scaled = raised / (1 + shoulder * raised);
    return scaled + (maxf(v, scaled) - scaled) * smooth(0.6f, 1, v);
}


void gr_proxy(const uint16_t *src, int32_t width, float gain, uint8_t *dst, int32_t first, int32_t last) {
    for (size_t i = (size_t)first * (size_t)width; i < (size_t)last * (size_t)width; i++) {
        for (int c = 0; c < 3; c++) dst[i * 4 + c] = (uint8_t)(tone(expose(maxf(half_to_float(src[i * 4 + c]), 0), gain, 0)) * 255 + 0.5f);
        dst[i * 4 + 3] = 255;
    }
}

int32_t gr_proxy_gpu(const uint16_t *src, int32_t width, int32_t height, const float *gain, uint8_t *dst, gpu_step *step) {
    const size_t pixels = (size_t)width * (size_t)height;
    if (!gpu_can_write(dst)) return 0;
    *step = (gpu_step){"develop_proxy", (int32_t)pixels, 1, 4, {{gain, sizeof *gain}, {src, pixels * 8}, {dst, pixels * 4}, {CURVE, sizeof CURVE}}};
    return 1;
}

// ---- 룩 ----

// 인화지: 종이의 흰색은 원본보다 어둡고 검정은 조금 떠 있으며, 진한 색일수록 염료처럼 차분해진다.
// AmelieCam이 시네틴트 앱의 결과물을 참고해 정했던 값이다(엔진 v8). 나중에 더한 누런 바랜 색은 넣지 않는다.
static const float PRINT_LIGHT = 0.64f, PRINT_BLACK = 0.011f, PRINT_MUTE = 0.14f;

static double srgb_decode(double v) {
    if (v <= 0.04045) return v / 12.92;
    const double t = (v + 0.055) / 1.055, square = t * t; // t^2.4 = t² × (t²의 다섯제곱근)
    double root = 1;
    for (int i = 0; i < 24; i++) root = (4 * root + square / (root * root * root * root)) / 5;
    return square * root;
}

static double srgb_encode(double v) {
    if (v <= 0.0031308) return v * 12.92;
    const double quarter = __builtin_sqrt(__builtin_sqrt(v)); // v^(1/2.4) = (v^(1/4)의 세제곱근)⁵
    double root = 1;
    for (int i = 0; i < 24; i++) root = (2 * root + quarter / (root * root)) / 3;
    return 1.055 * root * root * root * root * root - 0.055;
}

static inline float table(const float *values, float v) {
    const float p = clamp01(v) * LOOK_STEPS;
    int32_t i = (int32_t)p;
    if (i > LOOK_STEPS - 1) i = LOOK_STEPS - 1;
    return values[i] + (values[i + 1] - values[i]) * (p - (float)i);
}

static inline node find_node(float v) {
    const float p = clamp01(v) * (LUT_SIZE - 1);
    node n = {(int32_t)p, 0};
    if (n.i > LUT_SIZE - 2) n.i = LUT_SIZE - 2;
    n.f = p - (float)n.i;
    return n;
}

static inline color4 sample_lut(const color4 *lut, node r, node g, node b) {
    enum { N = LUT_SIZE };
    const color4 *b0 = lut + (b.i * N + g.i) * N + r.i, *g0 = b0 + N, *b1 = b0 + N * N, *g1 = b1 + N;
    const color4 p = b0[0] + (b0[1] - b0[0]) * r.f, q = g0[0] + (g0[1] - g0[0]) * r.f;
    const color4 s = b1[0] + (b1[1] - b1[0]) * r.f, t = g1[0] + (g1[1] - g1[0]) * r.f;
    const color4 low = p + (q - p) * g.f, high = s + (t - s) * g.f;
    return low + (high - low) * b.f;
}

gr_look *gr_look_create(const uint8_t *lut, int32_t length, int32_t uses_print) {
    if (lut && length != LUT_NODES * 3 * 2) return NULL;
    gr_look *look = malloc(sizeof *look);
    if (!look) return NULL;
    look->uses_lut = lut != NULL;
    look->uses_print = uses_print != 0;
    for (int32_t i = 0; i < LUT_NODES; i++) {
        float rgb[3] = {0, 0, 0};
        for (int c = 0; lut && c < 3; c++) rgb[c] = (float)(lut[(i * 3 + c) * 2] | lut[(i * 3 + c) * 2 + 1] << 8) / 65535;
        look->lut[i] = (color4){rgb[0], rgb[1], rgb[2], 0};
    }
    for (int32_t i = 0; i <= LOOK_STEPS; i++) {
        const double v = (double)i / LOOK_STEPS;
        look->light[i] = (float)srgb_decode(v);
        look->shown[i] = (float)srgb_encode(v * v);
    }
    return look;
}

void gr_look_destroy(gr_look *look) { free(look); }

void gr_look_apply(const gr_look *look, float *rgb) {
    if (look->uses_lut) {
        const color4 mixed = sample_lut(look->lut, find_node(rgb[0]), find_node(rgb[1]), find_node(rgb[2]));
        for (int c = 0; c < 3; c++) rgb[c] = mixed[c];
    }
    if (!look->uses_print) return;
    float light[3];
    for (int c = 0; c < 3; c++) light[c] = table(look->light, rgb[c]);
    const float high = maxf(light[0], maxf(light[1], light[2])), low = -maxf(-light[0], maxf(-light[1], -light[2]));
    const float gray = 0.2126f * light[0] + 0.7152f * light[1] + 0.0722f * light[2];
    const float keep = high > 0 ? 1 - PRINT_MUTE * (high - low) / high : 1;
    for (int c = 0; c < 3; c++)
        rgb[c] = table(look->shown, __builtin_sqrtf((gray + (light[c] - gray) * keep) * PRINT_LIGHT + PRINT_BLACK));
}

// ---- 작업 ----

static inline size_t plane_bytes(const gr_job *j) { return (size_t)j->gw * (size_t)j->gh * 3 * sizeof(float); }
static inline size_t veil_bytes(const gr_job *j) { return (size_t)j->vw * (size_t)j->vh * 3 * sizeof(float); }

gr_job *gr_create(const uint16_t *src, int32_t width, int32_t height, gr_settings settings, uint8_t *dst) {
    if (!src || !dst || width < 1 || height < 1 || width > 16384 || height > 16384 ||
        !(settings.gain > 0 && settings.gain < 1000) || !(settings.shoulder >= 0 && settings.shoulder < 1000) || !(settings.hdf >= 0 && settings.hdf <= 2) ||
        !(settings.grain >= 0 && settings.grain <= 4)) return NULL;
    gr_job *j = calloc(1, sizeof *j);
    if (!j) return NULL;
    const int32_t longer = width > height ? width : height;
    j->src = src;
    j->dst = dst;
    j->width = width;
    j->height = height;
    j->settings = settings;
    if (settings.sharpen < 0) j->settings.sharpen = SHARPEN;
    j->factor = clampi((longer + WORK_SIZE / 2) / WORK_SIZE, 1, 16);
    j->gw = (width + j->factor - 1) / j->factor;
    j->gh = (height + j->factor - 1) / j->factor;
    j->vw = (j->gw + VEIL_SCALE - 1) / VEIL_SCALE;
    j->vh = (j->gh + VEIL_SCALE - 1) / VEIL_SCALE;
    j->decoded = malloc(65536 * sizeof(float));
    int ready = j->decoded != NULL;
    const double scales[5] = {1, 1.0 / j->factor, 1.0 / j->factor, 1.0 / (j->factor * VEIL_SCALE), 1};
    for (int i = 0; i < 5; i++) {
        const double sigma = i < 4 ? (double)HDF_SIZE[i] * longer * scales[i] : (double)SHARPEN_SIZE;
        j->kernels[i] = make_kernel(sigma > 0.3 ? sigma : 0.3, &j->radii[i]);
        ready = ready && j->kernels[i];
    }
    if (settings.hdf > 0) {
        for (int i = 0; i < 4; i++) ready = (j->planes[i] = gpu_pages(plane_bytes(j))) && ready;
        for (int i = 0; i < 2; i++) ready = (j->veil[i] = gpu_pages(veil_bytes(j))) && ready;
    }
    if (settings.grain > 0) {
        const double sigma = (double)GRAIN_SIZE * longer;
        j->grain = make_grain(sigma > 0.3 ? sigma : 0.3);
        ready = ready && j->grain;
    }
    if (!ready) {
        gr_destroy(j);
        return NULL;
    }
    for (int32_t i = 0; i < 65536; i++) {
        const float v = half_to_float((uint16_t)i);
        j->decoded[i] = v > 0 && v < 1000 ? v : 0; // 색 영역 밖의 음수와 깨진 값은 0으로 본다
    }
    return j;
}

void gr_destroy(gr_job *job) {
    if (!job) return;
    for (int i = 0; i < 4; i++) free(job->planes[i]);
    for (int i = 0; i < 2; i++) free(job->veil[i]);
    free(job->decoded);
    free(atomic_exchange(&spare_grain, job->grain));
    free(job->noise);
    free(job->strip);
    for (int i = 0; i < 5; i++) free(job->kernels[i]);
    free(job);
}

int32_t gr_pass_count(void) { return PASS_COUNT; }

int32_t gr_pass_rows(const gr_job *job, int32_t pass) {
    if (pass == PASS_COUNT - 1) return job->height;
    if (job->settings.hdf <= 0) return 0;
    return pass < 5 ? job->gh : job->vh;
}

// ---- HDF ----

static void shrink_rows(const gr_job *j, int32_t first, int32_t last) {
    const float *dec = j->decoded;
    const int32_t f = j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        float *out = j->planes[0] + (size_t)gy * j->gw * 3;
        const int32_t y1 = clampi((gy + 1) * f, 0, j->height);
        for (int32_t gx = 0; gx < j->gw; gx++, out += 3) {
            const int32_t x1 = clampi((gx + 1) * f, 0, j->width);
            float sum[3] = {0, 0, 0};
            int32_t count = 0;
            for (int32_t y = gy * f; y < y1; y++) {
                const uint16_t *p = j->src + ((size_t)y * j->width + gx * f) * 4;
                for (int32_t x = gx * f; x < x1; x++, p += 4, count++) {
                    const float r = dec[p[0]], g = dec[p[1]], b = dec[p[2]];
                    const float extra = 1 + CLIPPED_EXTRA * smooth(0.85f, 1, maxf(r, maxf(g, b)));
                    sum[0] += r * extra;
                    sum[1] += g * extra;
                    sum[2] += b * extra;
                }
            }
            for (int c = 0; c < 3; c++) out[c] = sum[c] / (float)count;
        }
    }
}

static void blur_h(const float *in, float *out, int32_t w, const float *k, int32_t r, int32_t first, int32_t last) {
    float *line = scratch(((size_t)w + 2 * (size_t)r) * 3);
    for (int32_t y = first; y < last; y++) {
        const float *from = in + (size_t)y * w * 3;
        float *restrict to = out + (size_t)y * w * 3;
        for (int32_t x = -r; x < w + r; x++) memcpy(line + (x + r) * 3, from + clampi(x, 0, w - 1) * 3, 3 * sizeof(float));
        memset(to, 0, (size_t)w * 3 * sizeof(float));
        for (int32_t i = 0; i <= 2 * r; i++) {
            const float *restrict shifted = line + i * 3;
            const float weight = k[i];
            for (int32_t x = 0; x < w * 3; x++) to[x] += weight * shifted[x];
        }
    }
    free(line);
}

static void blur_v(const float *in, float *out, int32_t w, int32_t h, const float *k, int32_t r, int32_t first, int32_t last) {
    for (int32_t y = first; y < last; y++) {
        float *restrict to = out + (size_t)y * w * 3;
        memset(to, 0, (size_t)w * 3 * sizeof(float));
        for (int32_t i = -r; i <= r; i++) {
            const float *restrict from = in + (size_t)clampi(y + i, 0, h - 1) * w * 3;
            const float weight = k[i + r];
            for (int32_t x = 0; x < w * 3; x++) to[x] += weight * from[x];
        }
    }
}

// 아주 넓은 번짐은 한 번 더 줄여서 계산한다.
static void shrink_veil(const gr_job *j, int32_t first, int32_t last) {
    const float *in = j->planes[0];
    for (int32_t vy = first; vy < last; vy++) {
        for (int32_t vx = 0; vx < j->vw; vx++) {
            const int32_t x1 = clampi((vx + 1) * VEIL_SCALE, 0, j->gw), y1 = clampi((vy + 1) * VEIL_SCALE, 0, j->gh);
            float sum[3] = {0, 0, 0};
            int32_t count = 0;
            for (int32_t y = vy * VEIL_SCALE; y < y1; y++)
                for (int32_t x = vx * VEIL_SCALE; x < x1; x++, count++)
                    for (int c = 0; c < 3; c++) sum[c] += in[((size_t)y * j->gw + x) * 3 + c];
            for (int c = 0; c < 3; c++) j->veil[0][((size_t)vy * j->vw + vx) * 3 + c] = sum[c] / (float)count;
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
    p = p < 0 ? 0 : (p > (float)(size - 1) ? (float)(size - 1) : p);
    position r = {(int32_t)p, 0, 0};
    r.i1 = r.i0 + 1 < size ? r.i0 + 1 : r.i0;
    r.f = p - (float)r.i0;
    return r;
}

// 두 줄을 세로로 미리 섞어 둔다.
static void mix_rows(const float *in, int32_t w, position y, float *out) {
    const float *r0 = in + (size_t)y.i0 * w * 3, *r1 = in + (size_t)y.i1 * w * 3;
    for (int32_t x = 0; x < w * 3; x++) out[x] = r0[x] + (r1[x] - r0[x]) * y.f;
}

// ---- 현상 ----

static inline float luma(const float *p) { return 0.2126f * p[0] + 0.7152f * p[1] + 0.0722f * p[2]; }

static const float *grain_row(const gr_job *j, int32_t y) {
    return j->grain ? j->grain->tile + (size_t)(y & (GRAIN_TILE - 1)) * GRAIN_TILE : NULL;
}

static void develop_rows(const gr_job *j, int32_t first, int32_t last) {
    const int32_t w = j->width, sr = j->radii[4], tr = j->settings.hdf > 0 ? j->radii[0] : 0;
    const float hdf = j->settings.hdf, gain = j->settings.gain, shoulder = j->settings.shoulder;
    const float kept = 1 - hdf * (HDF_PART[0] + HDF_PART[1] + HDF_PART[2] + HDF_PART[3]);
    // 선명도 보정은 위아래 줄도 봐야 하므로 그만큼 더 현상한다.
    const int32_t top = first - sr, rows = last - first + 2 * sr;
    float *shown = scratch((size_t)rows * w * 3), *bright = scratch((size_t)rows * w);
    float *line = scratch(((size_t)w + 2 * (size_t)tr) * 3), *sharp = scratch((size_t)w * 3);
    float *mixed = scratch((size_t)(j->gw * 2 + j->vw) * 3), *wide = mixed + j->gw * 3, *veil = wide + j->gw * 3;
    float *around = scratch((size_t)w + 2 * (size_t)sr), *smoothed = scratch((size_t)w);
    position *px = malloc((size_t)w * 2 * sizeof(position));
    if (!px) abort();
    for (int32_t x = 0; x < w; x++) {
        px[x] = locate(x, 1 / (float)j->factor, j->gw);
        px[w + x] = locate(x, 1 / (float)(j->factor * VEIL_SCALE), j->vw);
    }

    for (int32_t row = 0; row < rows; row++) {
        const int32_t y = clampi(top + row, 0, j->height - 1);
        const uint16_t *in = j->src + (size_t)y * w * 4;
        for (int32_t x = 0; x < w; x++) for (int c = 0; c < 3; c++) sharp[x * 3 + c] = j->decoded[in[x * 4 + c]];
        float *out = shown + (size_t)row * w * 3;
        if (hdf > 0) {
            // 가장 좁은 번짐은 원본 크기에서 계산한다.
            memset(line, 0, ((size_t)w + 2 * (size_t)tr) * 3 * sizeof(float));
            for (int32_t i = -tr; i <= tr; i++) {
                const uint16_t *p = j->src + (size_t)clampi(y + i, 0, j->height - 1) * w * 4;
                const float weight = j->kernels[0][i + tr];
                float *to = line + tr * 3;
                for (int32_t x = 0; x < w; x++, p += 4, to += 3) for (int c = 0; c < 3; c++) to[c] += weight * j->decoded[p[c]];
            }
            for (int32_t x = 0; x < tr; x++) {
                memcpy(line + x * 3, line + tr * 3, 3 * sizeof(float));
                memcpy(line + (tr + w + x) * 3, line + (tr + w - 1) * 3, 3 * sizeof(float));
            }
            memset(out, 0, (size_t)w * 3 * sizeof(float));
            for (int32_t i = 0; i <= 2 * tr; i++) {
                const float *restrict shifted = line + i * 3;
                const float weight = j->kernels[0][i] * HDF_PART[0] * hdf;
                for (int32_t x = 0; x < w * 3; x++) out[x] += weight * shifted[x];
            }
            const position gy = locate(y, 1 / (float)j->factor, j->gh), vy = locate(y, 1 / (float)(j->factor * VEIL_SCALE), j->vh);
            mix_rows(j->planes[2], j->gw, gy, mixed);
            mix_rows(j->planes[3], j->gw, gy, wide);
            mix_rows(j->veil[0], j->vw, vy, veil);
            for (int32_t x = 0; x < w; x++) {
                const position a = px[x], b = px[w + x];
                for (int c = 0; c < 3; c++) {
                    const float m = mixed[a.i0 * 3 + c] + (mixed[a.i1 * 3 + c] - mixed[a.i0 * 3 + c]) * a.f;
                    const float n = wide[a.i0 * 3 + c] + (wide[a.i1 * 3 + c] - wide[a.i0 * 3 + c]) * a.f;
                    const float v = veil[b.i0 * 3 + c] + (veil[b.i1 * 3 + c] - veil[b.i0 * 3 + c]) * b.f;
                    out[x * 3 + c] += sharp[x * 3 + c] * kept + hdf * (HDF_PART[1] * m + HDF_PART[2] * n + HDF_PART[3] * v);
                }
            }
        } else {
            memcpy(out, sharp, (size_t)w * 3 * sizeof(float));
        }
        for (int32_t x = 0; x < w * 3; x++) out[x] = tone(expose(out[x], gain, shoulder));
        for (int32_t x = 0; x < w; x++) bright[(size_t)row * w + x] = luma(out + x * 3);
    }

    for (int32_t y = first; y < last; y++) {
        const float *from = shown + (size_t)(y - top) * w * 3, *own = bright + (size_t)(y - top) * w;
        memset(smoothed, 0, (size_t)w * sizeof(float));
        for (int32_t i = -sr; i <= sr; i++) {
            const float *restrict near = bright + (size_t)(y - top + i) * w;
            const float weight = j->kernels[4][i + sr];
            for (int32_t x = 0; x < w; x++) smoothed[x] += weight * near[x];
        }
        for (int32_t x = -sr; x < w + sr; x++) around[x + sr] = smoothed[clampi(x, 0, w - 1)];
        uint8_t *out = j->dst + (size_t)y * w * 4;
        const float *grain = grain_row(j, y);
        uint32_t noise = (uint32_t)y * 2654435761u ^ 0x9E3779B9u;
        for (int32_t x = 0; x < w; x++, out += 4) {
            float mean = 0;
            for (int32_t i = 0; i <= 2 * sr; i++) mean += j->kernels[4][i] * around[x + i];
            float detail = own[x] - mean;
            detail = detail > SHARPEN_CORE ? detail - SHARPEN_CORE : detail < -SHARPEN_CORE ? detail + SHARPEN_CORE : 0;
            float change = j->settings.sharpen * detail;
            if (grain) { // 중간 밝기에서 가장 잘 보이고 검정과 흰색에서는 옅다
                const float v = clamp01(own[x]);
                change += grain[x & (GRAIN_TILE - 1)] * j->settings.grain * GRAIN_STRENGTH * (0.25f + 3 * v * (1 - v));
            }
            // 하늘처럼 고른 곳에 띠가 보이지 않게 반올림을 흩뜨린다.
            noise ^= noise << 13;
            noise ^= noise >> 17;
            noise ^= noise << 5;
            const float round = (float)(noise >> 8) * (1.0f / 16777216);
            float rgb[3];
            for (int c = 0; c < 3; c++) rgb[c] = clamp01(from[x * 3 + c] + change);
            if (j->settings.look) gr_look_apply(j->settings.look, rgb);
            for (int c = 0; c < 3; c++) {
                const float v = rgb[c] * 255;
                out[c] = v >= 254.5f ? 255 : (uint8_t)(v + round);
            }
            out[3] = 255;
        }
    }
    free(shown);
    free(bright);
    free(line);
    free(sharp);
    free(mixed);
    free(around);
    free(smoothed);
    free(px);
}

// 가로나 세로로 번지게 하는 패스가 읽는 면, 쓰는 면, 번짐의 종류
typedef struct {
    const float *in;
    float *out;
    int32_t kernel, vertical;
} spread;

static spread spread_of(const gr_job *j, int32_t pass) {
    switch (pass) {
    case 1: return (spread){j->planes[0], j->planes[1], 1, 0};
    case 2: return (spread){j->planes[1], j->planes[2], 1, 1};
    case 3: return (spread){j->planes[0], j->planes[1], 2, 0};
    case 4: return (spread){j->planes[1], j->planes[3], 2, 1};
    case 6: return (spread){j->veil[0], j->veil[1], 3, 0};
    default: return (spread){j->veil[1], j->veil[0], 3, 1};
    }
}

void gr_run(const gr_job *job, int32_t pass, int32_t first, int32_t last) {
    if (first >= last) return;
    if (pass == 0) return shrink_rows(job, first, last);
    if (pass == 5) return shrink_veil(job, first, last);
    if (pass == PASS_COUNT - 1) return develop_rows(job, first, last);
    const spread s = spread_of(job, pass);
    const int32_t w = pass < 5 ? job->gw : job->vw, h = pass < 5 ? job->gh : job->vh;
    if (s.vertical) blur_v(s.in, s.out, w, h, job->kernels[s.kernel], job->radii[s.kernel], first, last);
    else blur_h(s.in, s.out, w, job->kernels[s.kernel], job->radii[s.kernel], first, last);
}

// ---- GPU ----

// develop_rows가 쓰는 난수를 NOISE_STEP칸마다 적어 둔다. 한 칸씩 밟지 않고, 한꺼번에 밟은 결과를 바이트마다 미리 구해 합친다.
static uint32_t *make_noise(int32_t width, int32_t height) {
    const int32_t steps = (width + NOISE_STEP - 1) / NOISE_STEP;
    uint32_t *noise = gpu_pages((size_t)steps * (size_t)height * sizeof(uint32_t)), leap[4][256];
    if (!noise) return NULL;
    for (uint32_t byte = 0; byte < 4; byte++)
        for (uint32_t value = 0; value < 256; value++) {
            uint32_t state = value << (byte * 8);
            for (int i = 0; i < NOISE_STEP; i++) {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
            }
            leap[byte][value] = state;
        }
    for (int32_t y = 0; y < height; y++) {
        uint32_t state = (uint32_t)y * 2654435761u ^ 0x9E3779B9u;
        for (int32_t i = 0; i < steps; i++) {
            noise[(size_t)y * steps + i] = state;
            state = leap[0][state & 255] ^ leap[1][state >> 8 & 255] ^ leap[2][state >> 16 & 255] ^ leap[3][state >> 24];
        }
    }
    return noise;
}

int32_t gr_gpu(gr_job *j, int32_t pass, gpu_step *steps) {
    if (!gr_pass_rows(j, pass)) return 0;
    const size_t pixels = (size_t)j->width * (size_t)j->height;
    const gpu_memory photo = {j->src, pixels * 8}, plane = {j->planes[0], plane_bytes(j)};
    develop_shape shape = {j->width, j->height, j->factor, j->gw, j->gh, j->vw, j->vh, j->settings.hdf > 0 ? j->radii[0] : 0, j->radii[4], 0, 0,
        j->grain != NULL, j->settings.look != NULL, j->settings.gain, j->settings.shoulder, j->settings.hdf,
        1 - j->settings.hdf * (HDF_PART[0] + HDF_PART[1] + HDF_PART[2] + HDF_PART[3]), j->settings.sharpen, j->settings.grain,
        {HDF_PART[0], HDF_PART[1], HDF_PART[2], HDF_PART[3]}};
    if (pass == 0 || pass == 5) {
        j->shapes[0] = shape;
        *steps = pass ? (gpu_step){"develop_shrink_veil", j->vw, j->vh, 3, {{j->shapes, sizeof shape}, plane, {j->veil[0], veil_bytes(j)}}}
                      : (gpu_step){"develop_shrink", j->gw, j->gh, 3, {{j->shapes, sizeof shape}, photo, plane}};
        return 1;
    }
    if (pass < PASS_COUNT - 1) {
        const spread s = spread_of(j, pass);
        const int32_t w = pass < 5 ? j->gw : j->vw, h = pass < 5 ? j->gh : j->vh;
        const size_t bytes = pass < 5 ? plane_bytes(j) : veil_bytes(j);
        j->spreads[pass] = (spread_shape){w, h, j->radii[s.kernel], s.vertical};
        *steps = (gpu_step){"develop_spread", w, h, 4, {{&j->spreads[pass], sizeof(spread_shape)}, {s.in, bytes}, {s.out, bytes},
            {j->kernels[s.kernel], (size_t)(2 * j->radii[s.kernel] + 1) * sizeof(float)}}};
        return 1;
    }
    // 중간 결과가 커지지 않게 GPU_ROWS줄씩 나눠 현상하고 마무리한다. C처럼 선명도 보정이 보는 위아래 줄까지 현상한다.
    const int32_t sr = j->radii[4], count = (j->height + GPU_ROWS - 1) / GPU_ROWS;
    if (count * 2 > GPU_STEP_LIMIT || !gpu_can_write(j->dst)) return 0;
    const size_t strip = (size_t)(GPU_ROWS + 2 * sr) * (size_t)j->width * 4 * sizeof(float);
    if (!j->strip) j->strip = gpu_pages(strip);
    if (!j->noise) j->noise = make_noise(j->width, j->height);
    if (!j->strip || !j->noise) return 0;
    const gpu_memory none = {j->kernels[4], sizeof(float)}; // 쓰지 않는 자리
    for (int32_t i = 0; i < count; i++) {
        const int32_t first = i * GPU_ROWS, last = clampi(first + GPU_ROWS, 0, j->height);
        shape.top = first - sr;
        shape.first = first;
        j->shapes[i] = shape;
        const gpu_memory own = {&j->shapes[i], sizeof shape};
        const int hdf = j->settings.hdf > 0;
        steps[i * 2] = (gpu_step){"develop_tone", j->width, last - first + 2 * sr, 8, {own, photo, {j->strip, strip}, {CURVE, sizeof CURVE},
            {j->kernels[0], (size_t)(2 * j->radii[0] + 1) * sizeof(float)}, hdf ? (gpu_memory){j->planes[2], plane_bytes(j)} : none,
            hdf ? (gpu_memory){j->planes[3], plane_bytes(j)} : none, hdf ? (gpu_memory){j->veil[0], veil_bytes(j)} : none}};
        steps[i * 2 + 1] = (gpu_step){"develop_finish", j->width, last - first, 7, {own, {j->strip, strip}, {j->dst, pixels * 4},
            {j->kernels[4], (size_t)(2 * sr + 1) * sizeof(float)}, j->grain ? (gpu_memory){j->grain->tile, sizeof j->grain->tile} : none,
            {j->noise, (size_t)((j->width + NOISE_STEP - 1) / NOISE_STEP) * (size_t)j->height * sizeof(uint32_t)},
            j->settings.look ? (gpu_memory){j->settings.look, sizeof(gr_look)} : none}};
    }
    return count * 2;
}

// ---- 촬영 화면 ----

// 아이폰 영상은 GR보다 색이 진하다. 같은 장면을 아이폰 15 프로와 GR IIIx로 찍은 두 쌍에서 쟀다.
static const float VIEW_COLOR = 0.67f;

float gr_light(uint8_t value) { return (float)srgb_decode(value / 255.0); }

gr_view *gr_view_create(float gain, float shoulder, float fade, const gr_look *look) {
    gr_view *view = malloc(sizeof *view);
    if (!view) return NULL;
    for (int i = 0; i < 256; i++) view->light[i] = gr_light((uint8_t)i);
    for (int i = 0; i <= VIEW_STEPS; i++) view->shown[i] = (uint8_t)((fade + (1 - fade) * tone(expose((float)i / VIEW_STEPS, gain, shoulder))) * 255 + 0.5f);
    view->has_look = look != NULL;
    for (int i = 0; i < 256; i++) view->nodes[i] = find_node((float)i / 255);
    for (int32_t i = 0; look && i < LUT_NODES; i++) {
        float rgb[3];
        rgb[0] = (float)(i % LUT_SIZE) / (LUT_SIZE - 1);
        rgb[1] = (float)(i / LUT_SIZE % LUT_SIZE) / (LUT_SIZE - 1);
        rgb[2] = (float)(i / (LUT_SIZE * LUT_SIZE)) / (LUT_SIZE - 1);
        gr_look_apply(look, rgb);
        view->look[i] = (color4){rgb[0], rgb[1], rgb[2], 0};
    }
    return view;
}

void gr_view_destroy(gr_view *view) { free(view); }

size_t gr_view_size(void) { return sizeof(gr_view); }

void gr_view_run(const gr_view *view, uint8_t *pixels, int32_t width, int32_t first, int32_t last) {
    uint8_t *p = pixels + (size_t)first * (size_t)width * 4;
    for (size_t i = 0; i < (size_t)(last - first) * (size_t)width; i++, p += 4) {
        const float rgb[3] = {view->light[p[0]], view->light[p[1]], view->light[p[2]]}, gray = luma(rgb);
        for (int c = 0; c < 3; c++) p[c] = view->shown[(int32_t)(clamp01(gray + (rgb[c] - gray) * VIEW_COLOR) * VIEW_STEPS + 0.5f)];
        if (!view->has_look) continue;
        const color4 mixed = sample_lut(view->look, view->nodes[p[0]], view->nodes[p[1]], view->nodes[p[2]]) * 255 + 0.5f;
        for (int c = 0; c < 3; c++) p[c] = (uint8_t)mixed[c];
    }
}
