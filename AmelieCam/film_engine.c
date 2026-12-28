#include "film_engine.h"

#include <stdlib.h>
#include <string.h>

// arm64의 곱셈-덧셈 융합은 반올림을 바꾸므로 끈다. 기기 간 일치의 전제 조건.
#pragma STDC FP_CONTRACT OFF

enum { DEC_N = 1024, ENC_N = 4096, NOISE_N = 512, PASS_COUNT = 6 };

typedef struct {
    float vignette;       // 모서리에서 줄어드는 빛의 비율
    float vignette_start; // 여기까지는 어두워지지 않는다. 중심에서의 거리 제곱(모서리 = 1)
    float soften;         // 디지털 샤프닝을 푸는 흐림 반경(12MP 픽셀)
    float print_light;    // 빛의 양 배율. 흰색이 이 값까지 내려온다(선형)
    float print_black;    // 검정에 더하는 빛(선형)
    float print_mute;     // 진한 색일수록 채도를 줄이는 비율
    float print_grain;    // 검정에도 보이는 무채색 입자의 세기(sRGB 값)
    float match_grain;    // 작은 이미지(프리뷰)의 입자를 저장 사진을 줄여 본 세기에 맞추는 정도(0~1)
    // 밝은 곳에서 번지는 빛: 선형 휘도 glow_from부터 glow_gain의 기울기로 넓은 블룸과 좁은 할레이션이 생긴다.
    float glow_from, glow_gain;
    float bloom[3], halation[3]; // 번지는 빛의 색과 세기
    // 즉석 사진처럼 바랜 색: 밝기에 따라 더하는 RGB(sRGB 값)
    float fade_shadow[3], fade_mid[3], fade_light[3];
} fg_effects;

// 버전별 효과 강도. 앱에서 지난 버전으로 되돌릴 때 쓰므로 기존 줄은 고치지 말고 끝에 추가한다.
// 함께 고칠 곳: LookVersion.swift의 변경 기록.
enum { FIRST_VERSION = 10 }; // 첫 줄의 버전 번호. v1~v9는 삭제했다.
static const fg_effects VERSIONS[] = {
    // 10
    {0.78f, 0.43f, 3.1f, 0.64f, 0.0120f, 0.23f, 0.28f, 0.5f, 0.50f, 2.08f, {0.195f, 0.155f, 0.085f}, {0.28f, 0.065f, 0.015f},
     {-0.025f, -0.024f, -0.007f}, {0.118f, 0.068f, 0.002f}, {0, 0, -0.025f}},
};

int32_t fg_latest_version(void) {
    return FIRST_VERSION - 1 + (int32_t)(sizeof VERSIONS / sizeof VERSIONS[0]);
}

struct fg_engine {
    fg_effects effects;
    int32_t n;
    float *lut; // RGB, R이 가장 빠르게 변함
    float dec8[256];
    float dec[DEC_N + 2];
    float enc[ENC_N + 2];
    float noise[NOISE_N * NOISE_N];
};

struct fg_job {
    const fg_engine *engine;
    const uint8_t *src;
    uint8_t *dst;
    int32_t width, height;
    fg_rect crop;
    int32_t factor, gw, gh; // 글로우용 축소 배율과 크기
    float *glow;            // 5면: 하이라이트, 할레이션 임시/결과, 블룸 임시/결과
    float *kernels[3];      // 샤프닝 완화, 할레이션, 블룸
    int32_t radii[3];
    float grain_step, grain_strength;
    uint32_t noise_x, noise_y;
};

// ---- 표준 수학 라이브러리는 플랫폼마다 결과가 달라 직접 계산한다 ----

static double fg_exp(double x) {
    int32_t halvings = 0;
    while (x > 0.5 || x < -0.5) {
        x *= 0.5;
        halvings++;
    }
    double term = 1, sum = 1;
    for (int i = 1; i < 18; i++) {
        term *= x / i;
        sum += term;
    }
    while (halvings-- > 0) sum *= sum;
    return sum;
}

static double fg_log(double x) {
    double shift = 0;
    const double ln2 = 0.69314718055994530942;
    while (x < 0.75) {
        x *= 2;
        shift -= ln2;
    }
    while (x > 1.5) {
        x *= 0.5;
        shift += ln2;
    }
    double t = (x - 1) / (x + 1), t2 = t * t, power = t, sum = 0;
    for (int i = 1; i < 40; i += 2) {
        sum += power / i;
        power *= t2;
    }
    return shift + 2 * sum;
}

static double srgb_decode(double v) {
    return v <= 0.04045 ? v / 12.92 : fg_exp(2.4 * fg_log((v + 0.055) / 1.055));
}

static double srgb_encode(double v) {
    return v <= 0.0031308 ? v * 12.92 : 1.055 * fg_exp(fg_log(v) / 2.4) - 0.055;
}

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline int32_t clampi(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : (v > hi ? hi : v); }

static inline float table(const float *values, float position) {
    int32_t i = (int32_t)position;
    float f = position - (float)i;
    return values[i] + (values[i + 1] - values[i]) * f;
}

static inline float decode(const fg_engine *e, float v) { return table(e->dec, clamp01(v) * DEC_N); }
// 어두운 쪽 정밀도를 위해 제곱근 간격 표를 쓴다. sqrt는 IEEE 754가 결과를 고정한다.
static inline float encode(const fg_engine *e, float v) {
    return table(e->enc, __builtin_sqrtf(clamp01(v)) * ENC_N);
}

// ---- .cube ----

static const char *skip_space(const char *p, const char *end) {
    while (p < end && (*p == ' ' || *p == '\t' || *p == '\r')) p++;
    return p;
}

// 소수·지수 표기를 읽는다. 실패하면 NULL.
static const char *read_number(const char *p, const char *end, double *out) {
    p = skip_space(p, end);
    int negative = 0, digits = 0, exponent = 0, seen_point = 0;
    if (p < end && (*p == '-' || *p == '+')) negative = *p++ == '-';
    double mantissa = 0;
    for (; p < end; p++) {
        if (*p == '.' && !seen_point) {
            seen_point = 1;
        } else if (*p >= '0' && *p <= '9') {
            digits++;
            if (mantissa < 1e14) {
                mantissa = mantissa * 10 + (*p - '0');
                exponent -= seen_point;
            } else {
                exponent += !seen_point;
            }
        } else {
            break;
        }
    }
    if (!digits) return NULL;
    if (p < end && (*p == 'e' || *p == 'E')) {
        p++;
        int sign = 1, value = 0, count = 0;
        if (p < end && (*p == '-' || *p == '+')) sign = *p++ == '-' ? -1 : 1;
        for (; p < end && *p >= '0' && *p <= '9'; p++, count++) {
            if (value < 1000) value = value * 10 + (*p - '0');
        }
        if (!count) return NULL;
        exponent += sign * value;
    }
    if (p < end && *p != ' ' && *p != '\t' && *p != '\r') return NULL;
    exponent = clampi(exponent, -40, 40);
    double scale = 1;
    for (int i = exponent < 0 ? -exponent : exponent; i > 0; i--) scale *= 10;
    double value = exponent < 0 ? mantissa / scale : mantissa * scale;
    *out = negative ? -value : value;
    return p;
}

static int read_numbers(const char *p, const char *end, double *out, int count) {
    for (int i = 0; i < count; i++) {
        p = read_number(p, end, out + i);
        if (!p) return 0;
    }
    return skip_space(p, end) == end;
}

static int has_prefix(const char *p, const char *end, const char *word) {
    size_t n = strlen(word);
    return (size_t)(end - p) > n && !memcmp(p, word, n) && (p[n] == ' ' || p[n] == '\t');
}

static int parse_cube(fg_engine *e, const char *p, const char *end) {
    int32_t total = 0, count = 0;
    while (p < end) {
        const char *eol = p;
        while (eol < end && *eol != '\n') eol++;
        const char *line = skip_space(p, eol);
        p = eol < end ? eol + 1 : end;
        double v[3];
        if (line == eol || *line == '#' || has_prefix(line, eol, "TITLE")) continue;
        if (has_prefix(line, eol, "LUT_3D_SIZE")) {
            if (e->lut || !read_numbers(line + 11, eol, v, 1) || !(v[0] >= 2 && v[0] <= 64)) return 0;
            e->n = (int32_t)v[0];
            if ((double)e->n != v[0]) return 0;
            total = e->n * e->n * e->n;
            e->lut = malloc((size_t)total * 3 * sizeof(float));
            if (!e->lut) return 0;
        } else if (has_prefix(line, eol, "DOMAIN_MIN")) {
            if (!read_numbers(line + 10, eol, v, 3) || v[0] != 0 || v[1] != 0 || v[2] != 0) return 0;
        } else if (has_prefix(line, eol, "DOMAIN_MAX")) {
            if (!read_numbers(line + 10, eol, v, 3) || v[0] != 1 || v[1] != 1 || v[2] != 1) return 0;
        } else {
            if (count >= total || !read_numbers(line, eol, v, 3)) return 0;
            for (int c = 0; c < 3; c++) e->lut[count * 3 + c] = clamp01((float)v[c]);
            count++;
        }
    }
    return total > 0 && count == total;
}

fg_engine *fg_create(const char *cube, size_t length, int32_t version) {
    if (version < FIRST_VERSION || version > fg_latest_version()) return NULL;
    fg_engine *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->effects = VERSIONS[version - FIRST_VERSION];
    if (!parse_cube(e, cube, cube + length)) {
        fg_destroy(e);
        return NULL;
    }
    for (int i = 0; i < 256; i++) e->dec8[i] = (float)srgb_decode(i / 255.0);
    for (int i = 0; i <= DEC_N; i++) e->dec[i] = (float)srgb_decode((double)i / DEC_N);
    for (int i = 0; i <= ENC_N; i++) {
        double root = (double)i / ENC_N;
        e->enc[i] = (float)srgb_encode(root * root);
    }
    e->dec[DEC_N + 1] = e->dec[DEC_N];
    e->enc[ENC_N + 1] = e->enc[ENC_N];

    uint32_t state = 0x9E3779B9u;
    for (int i = 0; i < NOISE_N * NOISE_N; i++) {
        int32_t sum = 0; // 균등 난수 3개 합 → 종 모양 분포, 평균 0
        for (int k = 0; k < 3; k++) {
            state ^= state << 13;
            state ^= state >> 17;
            state ^= state << 5;
            sum += (int32_t)(state >> 22);
        }
        e->noise[i] = ((float)sum - 1534.5f) / 3069.0f;
    }
    return e;
}

void fg_destroy(fg_engine *engine) {
    if (!engine) return;
    free(engine->lut);
    free(engine);
}

// ---- 구도 ----

fg_rect fg_crop_ratio(int32_t width, int32_t height, int32_t long_side, int32_t short_side) {
    int32_t portrait = height > width;
    int64_t longer = portrait ? height : width, shorter = portrait ? width : height;
    // 비율보다 길쭉하면 긴 변을, 아니면 짧은 변을 자른다.
    if (longer * short_side > shorter * long_side) longer = shorter * long_side / short_side;
    else shorter = longer * short_side / long_side;
    fg_rect r = {0, 0, 0, 0};
    r.width = clampi((int32_t)(portrait ? shorter : longer), 1, width);
    r.height = clampi((int32_t)(portrait ? longer : shorter), 1, height);
    r.x = (width - r.width) / 2;
    r.y = (height - r.height) / 2;
    return r;
}

// ---- 작업 ----

static float *make_kernel(double sigma, int32_t *radius) {
    int32_t r = sigma > 0.2 ? (int32_t)(sigma * 3) + 1 : 0;
    float *k = malloc((size_t)(2 * r + 1) * sizeof(float));
    *radius = r;
    if (!k) return NULL;
    double sum = 0;
    for (int i = -r; i <= r; i++) sum += r ? fg_exp(-i * i / (2 * sigma * sigma)) : 1;
    for (int i = -r; i <= r; i++) k[i + r] = (float)((r ? fg_exp(-i * i / (2 * sigma * sigma)) : 1) / sum);
    return k;
}

fg_job *fg_job_create(const fg_engine *engine, const uint8_t *src, int32_t width, int32_t height,
                      fg_rect crop, uint8_t *dst, uint32_t seed) {
    if (!engine || !src || !dst || width < 1 || height < 1 || width > 16384 || height > 16384 ||
        crop.x < 0 || crop.y < 0 || crop.width < 1 || crop.height < 1 ||
        crop.x > width - crop.width || crop.y > height - crop.height) return NULL;
    fg_job *j = calloc(1, sizeof *j);
    if (!j) return NULL;
    j->engine = engine;
    j->src = src;
    j->dst = dst;
    j->width = width;
    j->height = height;
    j->crop = crop;

    // 반경과 입자 크기는 긴 변에 비례(12MP 긴 변 4032 기준)
    double scale = (width > height ? width : height) / 4032.0;
    j->factor = clampi((int32_t)(4 * scale + 0.5), 1, 16);
    j->gw = (width + j->factor - 1) / j->factor;
    j->gh = (height + j->factor - 1) / j->factor;
    j->glow = malloc((size_t)j->gw * (size_t)j->gh * 5 * sizeof(float));
    j->kernels[0] = make_kernel(engine->effects.soften * scale, &j->radii[0]);
    j->kernels[1] = make_kernel(18 * scale / j->factor, &j->radii[1]);
    j->kernels[2] = make_kernel(60 * scale / j->factor, &j->radii[2]);
    double grain = 2.2 * scale;
    j->grain_step = (float)(1 / (grain > 1 ? grain : 1));
    // 입자가 1픽셀보다 작으면 사진을 줄일 때처럼 서로 평균되어 약해진다. 1080 프리뷰에서 0.42배(실측).
    const double averaged = grain < 1 ? grain * (0.3 + 0.7 * grain) : 1;
    j->grain_strength = engine->effects.print_grain * (float)(1 - engine->effects.match_grain * (1 - averaged));
    uint32_t h = seed * 2654435761u;
    j->noise_x = h >> 23;
    j->noise_y = (h >> 14) & (NOISE_N - 1);
    if (!j->glow || !j->kernels[0] || !j->kernels[1] || !j->kernels[2]) {
        fg_job_destroy(j);
        return NULL;
    }
    return j;
}

void fg_job_destroy(fg_job *job) {
    if (!job) return;
    free(job->glow);
    for (int i = 0; i < 3; i++) free(job->kernels[i]);
    free(job);
}

int32_t fg_pass_count(void) { return PASS_COUNT; }

int32_t fg_pass_rows(const fg_job *job, int32_t pass) {
    return pass == PASS_COUNT - 1 ? job->crop.height : job->gh;
}

static float *plane(const fg_job *j, int32_t index) {
    return j->glow + (size_t)index * (size_t)j->gw * (size_t)j->gh;
}

static float *scratch(size_t count) {
    float *p = malloc(count * sizeof(float));
    if (!p) abort();
    return p;
}

// 밝은 부분만 부드럽게 분리해 축소한다.
static void highlight_rows(const fg_job *j, int32_t first, int32_t last) {
    const float *dec = j->engine->dec8;
    const float from = j->engine->effects.glow_from, gain = j->engine->effects.glow_gain;
    int32_t f = j->factor;
    for (int32_t gy = first; gy < last; gy++) {
        float *out = plane(j, 0) + (size_t)gy * j->gw;
        int32_t y1 = clampi((gy + 1) * f, 0, j->height);
        for (int32_t gx = 0; gx < j->gw; gx++) {
            int32_t x1 = clampi((gx + 1) * f, 0, j->width), count = 0;
            float sum = 0;
            for (int32_t y = gy * f; y < y1; y++) {
                const uint8_t *p = j->src + ((size_t)y * j->width + gx * f) * 4;
                for (int32_t x = gx * f; x < x1; x++, p += 4, count++) {
                    float luma = 0.2126f * dec[p[0]] + 0.7152f * dec[p[1]] + 0.0722f * dec[p[2]];
                    sum += clamp01((luma - from) * gain);
                }
            }
            out[gx] = sum / (float)count;
        }
    }
}

static void blur_rows_h(const fg_job *j, int32_t from, int32_t to, int32_t kernel, int32_t first, int32_t last) {
    int32_t r = j->radii[kernel], w = j->gw;
    const float *k = j->kernels[kernel];
    float *line = scratch((size_t)w + 2 * (size_t)r);
    for (int32_t y = first; y < last; y++) {
        const float *in = plane(j, from) + (size_t)y * w;
        float *restrict out = plane(j, to) + (size_t)y * w;
        for (int32_t x = -r; x < w + r; x++) line[x + r] = in[clampi(x, 0, w - 1)];
        memset(out, 0, (size_t)w * sizeof(float));
        for (int32_t i = 0; i <= 2 * r; i++) {
            const float *restrict shifted = line + i;
            float weight = k[i];
            for (int32_t x = 0; x < w; x++) out[x] += weight * shifted[x];
        }
    }
    free(line);
}

static void blur_rows_v(const fg_job *j, int32_t from, int32_t to, int32_t kernel, int32_t first, int32_t last) {
    int32_t r = j->radii[kernel], w = j->gw;
    for (int32_t y = first; y < last; y++) {
        float *restrict out = plane(j, to) + (size_t)y * w;
        memset(out, 0, (size_t)w * sizeof(float));
        for (int32_t i = -r; i <= r; i++) {
            const float *restrict in = plane(j, from) + (size_t)clampi(y + i, 0, j->gh - 1) * w;
            float weight = j->kernels[kernel][i + r];
            for (int32_t x = 0; x < w; x++) out[x] += weight * in[x];
        }
    }
}

static inline void sample_lut(const fg_engine *e, const float in[3], float out[3]) {
    int32_t i[3], n = e->n;
    float f[3];
    for (int c = 0; c < 3; c++) {
        float p = clamp01(in[c]) * (float)(n - 1);
        i[c] = (int32_t)p;
        if (i[c] > n - 2) i[c] = n - 2;
        f[c] = p - (float)i[c];
    }
    const float *base = e->lut + ((size_t)((i[2] * n + i[1]) * n + i[0])) * 3;
    const float *g1 = base + n * 3, *b1 = base + n * n * 3, *bg1 = b1 + n * 3;
    for (int c = 0; c < 3; c++) {
        float a = base[c] + (base[c + 3] - base[c]) * f[0];
        float b = g1[c] + (g1[c + 3] - g1[c]) * f[0];
        float d = b1[c] + (b1[c + 3] - b1[c]) * f[0];
        float h = bg1[c] + (bg1[c + 3] - bg1[c]) * f[0];
        float low = a + (b - a) * f[1], high = d + (h - d) * f[1];
        out[c] = low + (high - low) * f[2];
    }
}

static inline float bilinear(const float *r0, const float *r1, int32_t x0, int32_t x1, float fx, float fy) {
    float a = r0[x0] + (r0[x1] - r0[x0]) * fx, b = r1[x0] + (r1[x1] - r1[x0]) * fx;
    return a + (b - a) * fy;
}

// 축소면에서의 위치. 픽셀 중심 기준, 가장자리는 고정.
static inline float glow_position(const fg_job *j, int32_t v, int32_t size) {
    float p = ((float)v + 0.5f) / (float)j->factor - 0.5f;
    return p < 0 ? 0 : (p > (float)(size - 1) ? (float)(size - 1) : p);
}

static void final_rows(const fg_job *j, int32_t first, int32_t last) {
    const fg_engine *e = j->engine;
    const int32_t r = j->radii[0], w = j->crop.width, span = w + 2 * r, mask = NOISE_N - 1;
    const float *k = j->kernels[0];
    float *rows = scratch((size_t)span * 3), *soft = scratch((size_t)w * 3);
    const float *halation = plane(j, 2), *bloom = plane(j, 4);
    const fg_effects *fx = &e->effects;
    const float edge_scale = 1 / (1 - fx->vignette_start);
    const float half_w = (float)w * 0.5f, half_h = (float)j->crop.height * 0.5f;
    const float corner = 1 / (half_w * half_w + half_h * half_h);

    for (int32_t row = first; row < last; row++) {
        const int32_t y = j->crop.y + row;

        // 1. 디지털 샤프닝 완화 (선형광 가우시안, 세로 → 가로)
        memset(rows, 0, (size_t)span * 3 * sizeof(float));
        for (int32_t i = -r; i <= r; i++) {
            const uint8_t *line = j->src + (size_t)clampi(y + i, 0, j->height - 1) * j->width * 4;
            for (int32_t x = 0; x < span; x++) {
                const uint8_t *p = line + clampi(j->crop.x + x - r, 0, j->width - 1) * 4;
                for (int c = 0; c < 3; c++) rows[x * 3 + c] += k[i + r] * e->dec8[p[c]];
            }
        }
        memset(soft, 0, (size_t)w * 3 * sizeof(float));
        for (int32_t i = 0; i <= 2 * r; i++) {
            const float *shifted = rows + i * 3;
            for (int32_t x = 0; x < w * 3; x++) soft[x] += k[i] * shifted[x];
        }

        const float vy = (float)row + 0.5f - half_h;
        const float gy = glow_position(j, y, j->gh);
        const int32_t gy0 = (int32_t)gy, gy1 = clampi(gy0 + 1, 0, j->gh - 1);
        const float gfy = gy - (float)gy0;
        const float ny = (float)y * j->grain_step;
        const int32_t ny0 = (int32_t)ny;
        const float nfy = ny - (float)ny0;
        const float *n0 = e->noise + (size_t)((ny0 + (int32_t)j->noise_y) & mask) * NOISE_N;
        const float *n1 = e->noise + (size_t)((ny0 + 1 + (int32_t)j->noise_y) & mask) * NOISE_N;
        uint8_t *out = j->dst + (size_t)row * w * 4;

        for (int32_t cx = 0; cx < w; cx++, out += 4) {
            const int32_t x = j->crop.x + cx;
            float *s = soft + cx * 3;

            // 2. 비네팅: 색은 유지하고 빛의 양만 줄인다.
            const float vx = (float)cx + 0.5f - half_w, distance = (vx * vx + vy * vy) * corner;
            const float edge = (distance > fx->vignette_start ? distance - fx->vignette_start : 0) * edge_scale;
            const float light = 1 - fx->vignette * edge * edge;
            for (int c = 0; c < 3; c++) s[c] *= light;

            // 3. LUT: 선형 P3 → sRGB 인코딩 → LUT → 선형 P3
            float in[3] = {
                encode(e, 1.2249401f * s[0] - 0.2249404f * s[1]),
                encode(e, -0.0420569f * s[0] + 1.0420571f * s[1]),
                encode(e, -0.0196376f * s[0] - 0.0786361f * s[1] + 1.0982735f * s[2])
            };
            float graded[3];
            sample_lut(e, in, graded);
            const float lr = decode(e, graded[0]), lg = decode(e, graded[1]), lb = decode(e, graded[2]);
            float base[3] = {
                0.8224621f * lr + 0.1775380f * lg,
                0.0331941f * lr + 0.9668058f * lg,
                0.0170827f * lr + 0.0723974f * lg + 0.9105199f * lb
            };

            // 염료처럼 진한 색부터 채도를 줄인다.
            const float high = base[0] > base[1] ? (base[0] > base[2] ? base[0] : base[2])
                                                 : (base[1] > base[2] ? base[1] : base[2]);
            const float low = base[0] < base[1] ? (base[0] < base[2] ? base[0] : base[2])
                                                : (base[1] < base[2] ? base[1] : base[2]);
            const float gray = 0.2289746f * base[0] + 0.6917385f * base[1] + 0.0792869f * base[2];
            const float keep = high > 0 ? 1 - fx->print_mute * (high - low) / high : 1;
            for (int c = 0; c < 3; c++) base[c] = gray + (base[c] - gray) * keep;

            // 4. 넓은 금빛 블룸 + 좁은 붉은 할레이션 (스크린)
            const float gx = glow_position(j, x, j->gw);
            const int32_t gx0 = (int32_t)gx, gx1 = clampi(gx0 + 1, 0, j->gw - 1);
            const float gfx = gx - (float)gx0;
            const float wide = bilinear(bloom + (size_t)gy0 * j->gw, bloom + (size_t)gy1 * j->gw, gx0, gx1, gfx, gfy);
            const float tight = bilinear(halation + (size_t)gy0 * j->gw, halation + (size_t)gy1 * j->gw, gx0, gx1, gfx, gfy);

            float lit[3];
            for (int c = 0; c < 3; c++) {
                float dark = (1 - base[c]) * (1 - wide * fx->bloom[c]) * (1 - clamp01(tight * fx->halation[c]));
                lit[c] = encode(e, (1 - dark) * fx->print_light + fx->print_black);
            }

            // 5. 바랜 인화지: 밝기에 따라 색을 더한다.
            const float y1 = 0.2289746f * lit[0] + 0.6917385f * lit[1] + 0.0792869f * lit[2], y0 = 1 - y1;
            const float shadow = y0 * y0, mid = 4 * y1 * y0, bright = y1 * y1;

            // 6. 유기적 그레인. 모든 밝기에 무채색으로 더한다.
            const float nx = (float)x * j->grain_step;
            const int32_t nx0 = (int32_t)nx;
            const float noise = bilinear(n0, n1, (nx0 + (int32_t)j->noise_x) & mask,
                                         (nx0 + 1 + (int32_t)j->noise_x) & mask, nx - (float)nx0, nfy);

            for (int c = 0; c < 3; c++) {
                float v = clamp01(lit[c] + shadow * fx->fade_shadow[c] + mid * fx->fade_mid[c] + bright * fx->fade_light[c]);
                v += j->grain_strength * noise * (0.25f + 3 * v * (1 - v));
                out[c] = (uint8_t)(clamp01(v) * 255.0f + 0.5f);
            }
            out[3] = 255;
        }
    }
    free(rows);
    free(soft);
}

void fg_run(const fg_job *job, int32_t pass, int32_t first, int32_t last) {
    switch (pass) {
    case 0: highlight_rows(job, first, last); break;
    case 1: blur_rows_h(job, 0, 1, 1, first, last); break;
    case 2: blur_rows_v(job, 1, 2, 1, first, last); break;
    case 3: blur_rows_h(job, 0, 3, 2, first, last); break;
    case 4: blur_rows_v(job, 3, 4, 2, first, last); break;
    case 5: final_rows(job, first, last); break;
    default: break;
    }
}

// ---- 필름 액자 ----
// 치수의 단위는 pt이고 사진의 짧은 변이 FRAME_SHORT다(393pt 화면에 놓인 프리뷰의 높이).
// u, v는 긴 변이 가로로 오게 눕힌 사진의 왼쪽 위에서 잰 자리다. 세로 사진은 촬영 화면에서 보이던 그대로
// 위쪽 띠가 오른쪽에 온다.

#define FRAME_SHORT 329.0f
#define PRINT_CELL 0.6f // 글씨를 이루는 점의 간격
enum { FRAME_SAMPLES = 4, GLYPH_WIDTH = 5, GLYPH_HEIGHT = 7, GLYPH_ADVANCE = 8 };

typedef struct {
    float unit, width; // 1pt의 픽셀 수, 사진의 긴 변(pt)
    int32_t longer, shorter, bar, line, portrait, notches, letters;
    const char *print;
} frame_shape;

// 위쪽 띠의 안쪽 선: 사진 폭에서의 자리(0~1)와 사진을 덮는 깊이
static const float FRAME_EDGE[][2] = {
    {0, 1.3f}, {0.066f, 2.2f}, {0.129f, 3.0f}, {0.205f, 3.6f}, {0.3f, 3.9f}, {0.775f, 4.0f}, {0.788f, 0.9f},
    {0.884f, 0.9f}, {0.897f, 3.8f}, {0.944f, 3.8f}, {0.957f, 0.9f}, {1, 0.9f}};
static const float FRAME_TICKS[] = {0.03f, 0.036f, 0.042f, 0.072f, 0.1f}; // 위쪽 띠의 주황색 눈금 자리(0~1)
static const float FRAME_AMBER[3] = {0.910f, 0.576f, 0.165f}, FRAME_WHITE[3] = {1, 1, 1};

// 앱 이름에 쓰는 글자만 있다. 한 줄이 5비트다.
static const struct { char letter; uint8_t rows[GLYPH_HEIGHT]; } GLYPHS[] = {
    {'B', {30, 17, 17, 30, 17, 17, 30}}, {'D', {30, 17, 17, 17, 17, 17, 30}}, {'N', {17, 25, 21, 19, 17, 17, 17}},
    {'M', {17, 27, 21, 21, 17, 17, 17}}, {'T', {31, 4, 4, 4, 4, 4, 4}},       {'O', {14, 17, 17, 17, 17, 17, 14}},
    {'G', {14, 17, 16, 23, 17, 17, 14}}, {'R', {30, 17, 17, 30, 20, 18, 17}}, {'P', {30, 17, 17, 30, 16, 16, 16}},
    {'Y', {17, 17, 10, 4, 4, 4, 4}},     {'&', {12, 18, 20, 8, 21, 18, 13}}};

fg_rect fg_frame_place(int32_t width, int32_t height, int32_t *full_width, int32_t *full_height) {
    int32_t portrait = height > width, shorter = portrait ? width : height;
    int32_t bar = (int32_t)(shorter * FG_FRAME_BAR + 0.5), line = (int32_t)(shorter * FG_FRAME_LINE + 0.5);
    fg_rect r = {portrait ? bar : line, portrait ? line : bar, width, height};
    *full_width = width + r.x * 2;
    *full_height = height + r.y * 2;
    return r;
}

static float edge_depth(float place) {
    size_t i = 1, last = sizeof FRAME_EDGE / sizeof FRAME_EDGE[0] - 1;
    while (i < last && place > FRAME_EDGE[i][0]) i++;
    const float *a = FRAME_EDGE[i - 1], *b = FRAME_EDGE[i];
    return a[1] + (b[1] - a[1]) * (place - a[0]) / (b[0] - a[0]);
}

// 반지름 r로 둥근 모서리의 바깥인가. x, y는 두 변에서 떨어진 거리.
static int outside_corner(float x, float y, float r) {
    x = r - x;
    y = r - y;
    return x > 0 && y > 0 && x * x + y * y > r * r;
}

static int is_covered(const frame_shape *f, float u, float v) {
    float top = v - edge_depth(u / f->width), right = f->width - u, bottom = FRAME_SHORT - v;
    if (top < 0 || outside_corner(u, top, 4.5f) || outside_corner(right, top, 2) ||
        outside_corner(u, bottom, 1.5f) || outside_corner(right, bottom, 1.5f)) return 1;
    for (int32_t i = 0; i < f->notches; i++) {
        float y = v - FRAME_SHORT * 0.13f - 13.0f * (float)i;
        if (right * right + y * y < 1.7f * 1.7f) return 1;
    }
    return 0;
}

// 글씨는 오른쪽 가장자리 한가운데에서 아래로 읽는다. 세로 사진에서는 거꾸로 서지 않게 제자리에서 돌린다.
static int is_printed(const frame_shape *f, float u, float v) {
    float x = (v - FRAME_SHORT * 0.5f) / PRINT_CELL, y = (f->width - 5.5f - u) / PRINT_CELL + GLYPH_HEIGHT * 0.5f;
    float length = (float)(f->letters * GLYPH_ADVANCE - (GLYPH_ADVANCE - GLYPH_WIDTH));
    if (f->portrait) {
        x = length - x;
        y = GLYPH_HEIGHT - y;
    }
    if (x < 0 || y < 0 || x >= length || y >= GLYPH_HEIGHT) return 0;
    int32_t column = (int32_t)x % GLYPH_ADVANCE, row = (int32_t)y;
    float dx = x - (float)(int32_t)x - 0.5f, dy = y - (float)row - 0.5f;
    if (column >= GLYPH_WIDTH || dx * dx + dy * dy > 0.36f) return 0;
    for (size_t i = 0; i < sizeof GLYPHS / sizeof GLYPHS[0]; i++)
        if (GLYPHS[i].letter == f->print[(int32_t)x / GLYPH_ADVANCE]) return GLYPHS[i].rows[row] >> (GLYPH_WIDTH - 1 - column) & 1;
    return 0;
}

static float overlap(float a0, float a1, float b0, float b1) {
    float from = a0 > b0 ? a0 : b0, to = a1 < b1 ? a1 : b1;
    return to > from ? to - from : 0;
}

static void lay(float *pixel, const float *color, float alpha) {
    for (int32_t c = 0; c < 3; c++) pixel[c] = pixel[c] * (1 - alpha) + (color ? color[c] * alpha : 0);
    pixel[3] = pixel[3] * (1 - alpha) + alpha;
}

// x, y: 눕힌 프레임에서의 픽셀. pixel: 사진의 색(0~1), 사진 밖이면 불투명한 검은색
static void frame_pixel(const frame_shape *f, int32_t x, int32_t y, float *pixel) {
    float size = 1 / f->unit, u = (float)(x - f->line) * size, v = (float)(y - f->bar) * size;
    if (v < 0) { // 위쪽 띠의 희미한 선과 눈금
        float line = overlap(v, v + size, -17.9f, -17.3f) * f->unit, tick = 0;
        for (size_t i = 0; i < sizeof FRAME_TICKS / sizeof FRAME_TICKS[0]; i++)
            tick += overlap(u, u + size, FRAME_TICKS[i] * f->width, FRAME_TICKS[i] * f->width + 1.2f);
        lay(pixel, FRAME_WHITE, line * 0.11f);
        lay(pixel, FRAME_AMBER, tick * overlap(v, v + size, -19.5f, -15.9f) * f->unit * f->unit);
    }
    if (x < f->line || y < f->bar || x >= f->line + f->longer || y >= f->bar + f->shorter) return;
    int nears_edge = v < 9 || v + size > FRAME_SHORT - 2 || u + size > f->width - 2, nears_print = u + size > f->width - 8;
    if (!nears_edge && !nears_print) return;
    int32_t covered = 0, printed = 0;
    for (int32_t i = 0; i < FRAME_SAMPLES * FRAME_SAMPLES; i++) {
        float su = u + ((float)(i % FRAME_SAMPLES) + 0.5f) * size / FRAME_SAMPLES;
        float sv = v + ((float)(i / FRAME_SAMPLES) + 0.5f) * size / FRAME_SAMPLES;
        if (nears_edge) covered += is_covered(f, su, sv);
        if (nears_print) printed += is_printed(f, su, sv);
    }
    lay(pixel, NULL, (float)covered / (FRAME_SAMPLES * FRAME_SAMPLES));
    lay(pixel, FRAME_AMBER, (float)printed * 0.9f / (FRAME_SAMPLES * FRAME_SAMPLES));
}

void fg_frame_draw(const uint8_t *photo, int32_t width, int32_t height, const char *print, int32_t notches,
                   uint8_t *framed) {
    int32_t full_width, full_height, portrait = height > width;
    fg_rect place = fg_frame_place(width, height, &full_width, &full_height);
    frame_shape f = {.portrait = portrait, .notches = notches, .print = print, .letters = (int32_t)strlen(print),
                     .longer = portrait ? height : width, .shorter = portrait ? width : height,
                     .bar = portrait ? place.x : place.y, .line = portrait ? place.y : place.x};
    f.unit = (float)f.shorter / FRAME_SHORT;
    f.width = (float)f.longer / f.unit;
    int32_t margin = (int32_t)(9 * f.unit) + 1; // 액자의 무늬는 이보다 안쪽으로 들어오지 않는다
    for (int32_t y = 0; y < full_height; y++) {
        for (int32_t x = 0; x < full_width; x++) {
            int32_t column = x - place.x, row = y - place.y;
            uint8_t *out = framed + ((size_t)y * full_width + x) * 4;
            if (photo && column >= margin && row >= margin && column < width - margin && row < height - margin) {
                memcpy(out, photo + ((size_t)row * width + column) * 4, 4);
                continue;
            }
            int is_photo = column >= 0 && row >= 0 && column < width && row < height;
            float pixel[4] = {0, 0, 0, is_photo ? 0 : 1};
            if (is_photo && photo)
                for (int32_t c = 0; c < 4; c++) pixel[c] = (float)photo[((size_t)row * width + column) * 4 + c] / 255;
            frame_pixel(&f, portrait ? y : x, portrait ? full_width - 1 - x : y, pixel);
            for (int32_t c = 0; c < 4; c++) out[c] = (uint8_t)(pixel[c] * 255 + 0.5f);
        }
    }
}
