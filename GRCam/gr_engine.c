#include "gr_engine.h"

#include <stdlib.h>
#include <string.h>

#include "gr_curve.h"
#include "half.h"

// 곱셈-덧셈을 합쳐 계산하면 기기마다 끝자리가 달라진다.
#pragma STDC FP_CONTRACT OFF

// 0 줄이기, 1~2 조금 넓은 번짐, 3~4 넓은 번짐, 5 사진 전체로 번지는 빛, 6 현상
enum { PASS_COUNT = 7, WORK_SIZE = 1024, VEIL_SCALE = 8, GRAIN_TILE = 1024 };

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
    float *planes;  // 줄인 사진, 임시, 조금 넓은 번짐, 넓은 번짐. 각각 gw×gh의 RGB
    float *veil;    // 가장 넓은 번짐과 임시. vw×vh의 RGB
    float *kernels[5]; // 번짐 네 가지와 선명도 보정
    int32_t radii[5];
    float *decoded; // 16비트 실수 → float
    float *grain;   // 이어 붙일 수 있는 입자 무늬. GRAIN_TILE×GRAIN_TILE, 표준편차 1
};

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline float maxf(float a, float b) { return a > b ? a : b; }
static inline float minf(float a, float b) { return a < b ? a : b; }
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
static float *make_grain(double sigma) {
    const int32_t n = GRAIN_TILE, mask = n - 1;
    int32_t r;
    float *k = make_kernel(sigma, &r), *tile = malloc((size_t)n * n * sizeof(float)), *temp = malloc((size_t)n * n * sizeof(float));
    if (!k || !tile || !temp) {
        free(k);
        free(tile);
        free(temp);
        return NULL;
    }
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
    return tile;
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

gr_exposure gr_match(gr_levels shown, gr_levels photo, float usual) {
    if (!(shown.middle > 0.002f && photo.middle > 0.0002f && shown.high >= shown.middle && photo.high >= photo.middle))
        return (gr_exposure){usual, 0};
    // 곱하고 누른 결과 gv / (1 + sgv)가 중간값과 상위 1%에서 모두 화면과 같아지는 g와 s다.
    const float wanted = shown.middle / shown.high, given = photo.middle / photo.high;
    const float bend = minf(maxf((wanted - given) / maxf(1 - given, 0.05f), 0), 0.5f);
    const float gain = shown.middle / (photo.middle * (1 - bend));
    return (gr_exposure){minf(maxf(gain, 0.2f), 8), bend / shown.middle};
}

void gr_proxy(const uint16_t *src, int32_t width, float gain, uint8_t *dst, int32_t first, int32_t last) {
    for (size_t i = (size_t)first * (size_t)width; i < (size_t)last * (size_t)width; i++) {
        for (int c = 0; c < 3; c++) dst[i * 4 + c] = (uint8_t)(tone(expose(maxf(half_to_float(src[i * 4 + c]), 0), gain, 0)) * 255 + 0.5f);
        dst[i * 4 + 3] = 255;
    }
}

// ---- 룩 ----

// 인화지: 종이의 흰색은 원본보다 어둡고 검정은 조금 떠 있으며, 진한 색일수록 염료처럼 차분해진다.
// AmelieCam이 시네틴트 앱의 결과물을 참고해 정했던 값이다(엔진 v8). 나중에 더한 누런 바랜 색은 넣지 않는다.
static const float PRINT_LIGHT = 0.64f, PRINT_BLACK = 0.011f, PRINT_MUTE = 0.14f;

enum { LOOK_STEPS = 1024, LUT_COUNT = GR_LUT_SIZE * GR_LUT_SIZE * GR_LUT_SIZE * 3 };

struct gr_look {
    int32_t uses_lut, uses_print;
    float lut[LUT_COUNT];         // R이 가장 빠르게 변한다
    float light[LOOK_STEPS + 1];  // 화면의 값 → 빛의 양
    float shown[LOOK_STEPS + 1];  // 빛의 양의 제곱근 → 화면의 값
};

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

static inline void sample_lut(const float *lut, float *rgb) {
    enum { N = GR_LUT_SIZE };
    int32_t i[3];
    float f[3];
    for (int c = 0; c < 3; c++) {
        const float p = clamp01(rgb[c]) * (N - 1);
        i[c] = (int32_t)p;
        if (i[c] > N - 2) i[c] = N - 2;
        f[c] = p - (float)i[c];
    }
    const float *b0 = lut + ((i[2] * N + i[1]) * N + i[0]) * 3, *g0 = b0 + N * 3, *b1 = b0 + N * N * 3, *g1 = b1 + N * 3;
    for (int c = 0; c < 3; c++) {
        const float a = b0[c] + (b0[c + 3] - b0[c]) * f[0], b = g0[c] + (g0[c + 3] - g0[c]) * f[0];
        const float d = b1[c] + (b1[c + 3] - b1[c]) * f[0], e = g1[c] + (g1[c + 3] - g1[c]) * f[0];
        const float low = a + (b - a) * f[1], high = d + (e - d) * f[1];
        rgb[c] = low + (high - low) * f[2];
    }
}

gr_look *gr_look_create(const uint8_t *lut, int32_t length, int32_t uses_print) {
    if (lut && length != LUT_COUNT * 2) return NULL;
    gr_look *look = malloc(sizeof *look);
    if (!look) return NULL;
    look->uses_lut = lut != NULL;
    look->uses_print = uses_print != 0;
    for (int32_t i = 0; i < LUT_COUNT; i++) look->lut[i] = lut ? (float)(lut[i * 2] | lut[i * 2 + 1] << 8) / 65535 : 0;
    for (int32_t i = 0; i <= LOOK_STEPS; i++) {
        const double v = (double)i / LOOK_STEPS;
        look->light[i] = (float)srgb_decode(v);
        look->shown[i] = (float)srgb_encode(v * v);
    }
    return look;
}

void gr_look_destroy(gr_look *look) { free(look); }

void gr_look_apply(const gr_look *look, float *rgb) {
    if (look->uses_lut) sample_lut(look->lut, rgb);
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
        j->planes = malloc((size_t)j->gw * (size_t)j->gh * 4 * 3 * sizeof(float));
        j->veil = malloc((size_t)j->vw * (size_t)j->vh * 2 * 3 * sizeof(float));
        ready = ready && j->planes && j->veil;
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
    free(job->planes);
    free(job->veil);
    free(job->decoded);
    free(job->grain);
    for (int i = 0; i < 5; i++) free(job->kernels[i]);
    free(job);
}

int32_t gr_pass_count(void) { return PASS_COUNT; }

int32_t gr_pass_rows(const gr_job *job, int32_t pass) {
    if (pass == PASS_COUNT - 1) return job->height;
    if (job->settings.hdf <= 0) return 0;
    return pass == 5 ? 1 : job->gh;
}

static float *plane(const gr_job *j, int32_t index) {
    return j->planes + (size_t)index * (size_t)j->gw * (size_t)j->gh * 3;
}

// ---- HDF ----

static void shrink_rows(const gr_job *j, int32_t first, int32_t last) {
    const float *dec = j->decoded;
    const int32_t f = j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        float *out = plane(j, 0) + (size_t)gy * j->gw * 3;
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

// 아주 넓은 번짐은 한 번 더 줄여서 한꺼번에 계산한다.
static void make_veil(const gr_job *j) {
    const float *in = plane(j, 0);
    float *temp = j->veil + (size_t)j->vw * j->vh * 3;
    for (int32_t vy = 0; vy < j->vh; vy++) {
        for (int32_t vx = 0; vx < j->vw; vx++) {
            const int32_t x1 = clampi((vx + 1) * VEIL_SCALE, 0, j->gw), y1 = clampi((vy + 1) * VEIL_SCALE, 0, j->gh);
            float sum[3] = {0, 0, 0};
            int32_t count = 0;
            for (int32_t y = vy * VEIL_SCALE; y < y1; y++)
                for (int32_t x = vx * VEIL_SCALE; x < x1; x++, count++)
                    for (int c = 0; c < 3; c++) sum[c] += in[((size_t)y * j->gw + x) * 3 + c];
            for (int c = 0; c < 3; c++) j->veil[((size_t)vy * j->vw + vx) * 3 + c] = sum[c] / (float)count;
        }
    }
    blur_h(j->veil, temp, j->vw, j->kernels[3], j->radii[3], 0, j->vh);
    blur_v(temp, j->veil, j->vw, j->vh, j->kernels[3], j->radii[3], 0, j->vh);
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
    return j->grain ? j->grain + (size_t)(y & (GRAIN_TILE - 1)) * GRAIN_TILE : NULL;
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
            mix_rows(plane(j, 2), j->gw, gy, mixed);
            mix_rows(plane(j, 3), j->gw, gy, wide);
            mix_rows(j->veil, j->vw, vy, veil);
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

void gr_run(const gr_job *job, int32_t pass, int32_t first, int32_t last) {
    if (first >= last) return;
    const int32_t w = job->gw, h = job->gh;
    switch (pass) {
    case 0: shrink_rows(job, first, last); break;
    case 1: blur_h(plane(job, 0), plane(job, 1), w, job->kernels[1], job->radii[1], first, last); break;
    case 2: blur_v(plane(job, 1), plane(job, 2), w, h, job->kernels[1], job->radii[1], first, last); break;
    case 3: blur_h(plane(job, 0), plane(job, 1), w, job->kernels[2], job->radii[2], first, last); break;
    case 4: blur_v(plane(job, 1), plane(job, 3), w, h, job->kernels[2], job->radii[2], first, last); break;
    case 5: make_veil(job); break;
    case 6: develop_rows(job, first, last); break;
    default: break;
    }
}

// ---- 촬영 화면 ----

enum { VIEW_STEPS = 4096 };
// 아이폰 영상은 GR보다 색이 진하다. 같은 장면을 아이폰 15 프로와 GR IIIx로 찍은 두 쌍에서 쟀다.
static const float VIEW_COLOR = 0.67f;

struct gr_view {
    float light[256];
    uint8_t shown[VIEW_STEPS + 1]; // 빛의 양 → 화면의 값
    int32_t has_look;
    float look[LUT_COUNT]; // LUT와 인화지를 합쳐 둔 표. 프레임마다 따로 계산하면 느리다
};

float gr_light(uint8_t value) { return (float)srgb_decode(value / 255.0); }

gr_view *gr_view_create(float gain, const gr_look *look) {
    gr_view *view = malloc(sizeof *view);
    if (!view) return NULL;
    for (int i = 0; i < 256; i++) view->light[i] = gr_light((uint8_t)i);
    for (int i = 0; i <= VIEW_STEPS; i++) view->shown[i] = (uint8_t)(tone(expose((float)i / VIEW_STEPS, gain, 0)) * 255 + 0.5f);
    view->has_look = look != NULL;
    for (int32_t i = 0; look && i < LUT_COUNT / 3; i++) {
        float *rgb = view->look + i * 3;
        rgb[0] = (float)(i % GR_LUT_SIZE) / (GR_LUT_SIZE - 1);
        rgb[1] = (float)(i / GR_LUT_SIZE % GR_LUT_SIZE) / (GR_LUT_SIZE - 1);
        rgb[2] = (float)(i / (GR_LUT_SIZE * GR_LUT_SIZE)) / (GR_LUT_SIZE - 1);
        gr_look_apply(look, rgb);
    }
    return view;
}

void gr_view_destroy(gr_view *view) { free(view); }

void gr_view_run(const gr_view *view, uint8_t *pixels, int32_t width, int32_t first, int32_t last) {
    uint8_t *p = pixels + (size_t)first * (size_t)width * 4;
    for (size_t i = 0; i < (size_t)(last - first) * (size_t)width; i++, p += 4) {
        const float rgb[3] = {view->light[p[0]], view->light[p[1]], view->light[p[2]]}, gray = luma(rgb);
        for (int c = 0; c < 3; c++) p[c] = view->shown[(int32_t)(clamp01(gray + (rgb[c] - gray) * VIEW_COLOR) * VIEW_STEPS + 0.5f)];
        if (!view->has_look) continue;
        float shown[3] = {(float)p[0] / 255, (float)p[1] / 255, (float)p[2] / 255};
        sample_lut(view->look, shown);
        for (int c = 0; c < 3; c++) p[c] = (uint8_t)(shown[c] * 255 + 0.5f);
    }
}
