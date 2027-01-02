// C 엔진의 계산을 GPU로 한다. 계산의 순서와 식을 C와 똑같이 맞춰 결과도 같다.
// 고칠 때는 gr_engine.c에서 같은 일을 하는 함수도 함께 고친다.
#include "engine_shapes.h"

// 계산 순서를 바꾸거나 곱셈과 덧셈을 합치지 않는다.
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline float maxf(float a, float b) { return a > b ? a : b; }
static inline float minf(float a, float b) { return a < b ? a : b; }
static inline int32_t clampi(int32_t v, int32_t lo, int32_t hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline float smooth(float lo, float hi, float v) {
    const float t = clamp01((v - lo) / (hi - lo));
    return t * t * (3 - 2 * t);
}

// 16비트 실수는 half.h와 같은 방법으로 바꾼다.
static inline float decode(ushort v) { return float(as_type<half>(v)); }

struct position {
    int32_t i0, i1;
    float f;
};

static inline position locate(int32_t v, float scale, int32_t size) {
    float p = (float(v) + 0.5f) * scale - 0.5f;
    p = p < 0 ? 0 : minf(p, float(size - 1));
    position r = {int32_t(p), 0, 0};
    r.i1 = r.i0 + 1 < size ? r.i0 + 1 : r.i0;
    r.f = p - float(r.i0);
    return r;
}

// ---- 사진의 색과 HDF ----

static inline float3 released(ushort4 p) {
    float3 v;
    for (int c = 0; c < 3; c++) {
        const float one = decode(p[c]);
        v[c] = one > 0 && one < 1000 ? one : 0;
    }
    return v;
}

static inline float tone(float v, constant float *curve) {
    const float p = metal::precise::sqrt(clamp01(v)) * 256; // gr_curve.h의 CURVE_N
    int32_t i = int32_t(p);
    if (i > 255) i = 255;
    return curve[i] + (curve[i + 1] - curve[i]) * (p - float(i));
}

static inline float expose(float v, float gain, float shoulder) {
    const float raised = v * gain;
    if (shoulder <= 0 && gain >= 1) return raised;
    const float scaled = raised / (1 + shoulder * raised);
    return scaled + (maxf(v, scaled) - scaled) * smooth(0.6f, 1, v);
}

kernel void develop_shrink(constant develop_shape &s [[buffer(0)]], const device ushort4 *src [[buffer(1)]], device packed_float3 *out [[buffer(2)]],
                           uint2 at [[thread_position_in_grid]]) {
    const int32_t gx = at.x, gy = at.y;
    const int32_t x1 = clampi((gx + 1) * s.factor, 0, s.width), y1 = clampi((gy + 1) * s.factor, 0, s.height);
    float3 sum = 0;
    int32_t count = 0;
    for (int32_t y = gy * s.factor; y < y1; y++)
        for (int32_t x = gx * s.factor; x < x1; x++, count++) {
            const float3 rgb = released(src[y * s.width + x]);
            sum += rgb * (1 + 1.5f * smooth(0.85f, 1, maxf(rgb.r, maxf(rgb.g, rgb.b)))); // gr_engine.c의 CLIPPED_EXTRA
        }
    out[gy * s.gw + gx] = packed_float3(sum / float(count));
}

kernel void develop_shrink_veil(constant develop_shape &s [[buffer(0)]], const device packed_float3 *in [[buffer(1)]], device packed_float3 *out [[buffer(2)]],
                                uint2 at [[thread_position_in_grid]]) {
    const int32_t scale = 8, vx = at.x, vy = at.y; // gr_engine.c의 VEIL_SCALE
    const int32_t x1 = clampi((vx + 1) * scale, 0, s.gw), y1 = clampi((vy + 1) * scale, 0, s.gh);
    float3 sum = 0;
    int32_t count = 0;
    for (int32_t y = vy * scale; y < y1; y++)
        for (int32_t x = vx * scale; x < x1; x++, count++) sum += float3(in[y * s.gw + x]);
    out[vy * s.vw + vx] = packed_float3(sum / float(count));
}

kernel void develop_spread(constant spread_shape &s [[buffer(0)]], const device packed_float3 *in [[buffer(1)]], device packed_float3 *out [[buffer(2)]],
                           constant float *weights [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
    const int32_t x = at.x, y = at.y;
    float3 sum = 0;
    for (int32_t i = -s.radius; i <= s.radius; i++) {
        const int32_t from = s.vertical ? clampi(y + i, 0, s.height - 1) * s.width + x : y * s.width + clampi(x + i, 0, s.width - 1);
        sum += weights[i + s.radius] * float3(in[from]);
    }
    out[y * s.width + x] = packed_float3(sum);
}

static inline float3 sample_color(const device packed_float3 *map, int32_t width, position x, position y) {
    const float3 a = float3(map[y.i0 * width + x.i0]), b = float3(map[y.i0 * width + x.i1]);
    const float3 low = a + (float3(map[y.i1 * width + x.i0]) - a) * y.f, high = b + (float3(map[y.i1 * width + x.i1]) - b) * y.f;
    return low + (high - low) * x.f;
}

// develop_rows의 앞부분. 번진 빛을 섞고 곡선을 입힌 RGB와 그 밝기를 적는다.
kernel void develop_tone(constant develop_shape &s [[buffer(0)]], const device ushort4 *src [[buffer(1)]], device float4 *strip [[buffer(2)]],
                         constant float *curve [[buffer(3)]], constant float *weights [[buffer(4)]], const device packed_float3 *mixed [[buffer(5)]],
                         const device packed_float3 *wide [[buffer(6)]], const device packed_float3 *veil [[buffer(7)]], uint2 at [[thread_position_in_grid]]) {
    const int32_t x = at.x, y = clampi(s.top + int32_t(at.y), 0, s.height - 1);
    float3 rgb = released(src[y * s.width + x]);
    if (s.hdf > 0) {
        float3 out = 0;
        for (int32_t i = -s.narrow; i <= s.narrow; i++) {
            const int32_t nx = clampi(x + i, 0, s.width - 1);
            float3 line = 0;
            for (int32_t k = -s.narrow; k <= s.narrow; k++)
                line += weights[k + s.narrow] * released(src[clampi(y + k, 0, s.height - 1) * s.width + nx]);
            out += weights[i + s.narrow] * s.part[0] * s.hdf * line;
        }
        const float scale = 1 / float(s.factor), far_scale = 1 / float(s.factor * 8);
        const position gx = locate(x, scale, s.gw), gy = locate(y, scale, s.gh), vx = locate(x, far_scale, s.vw), vy = locate(y, far_scale, s.vh);
        const float3 m = sample_color(mixed, s.gw, gx, gy), n = sample_color(wide, s.gw, gx, gy), v = sample_color(veil, s.vw, vx, vy);
        rgb = out + (rgb * s.kept + s.hdf * (s.part[1] * m + s.part[2] * n + s.part[3] * v));
    }
    for (int c = 0; c < 3; c++) rgb[c] = tone(expose(rgb[c], s.gain, s.shoulder), curve);
    strip[at.y * s.width + x] = float4(rgb, 0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b);
}

static inline node find_node(float v) {
    const float p = clamp01(v) * (LUT_SIZE - 1);
    node n = {int32_t(p), 0};
    if (n.i > LUT_SIZE - 2) n.i = LUT_SIZE - 2;
    n.f = p - float(n.i);
    return n;
}

static inline color4 sample_lut(const device color4 *lut, node r, node g, node b) {
    const device color4 *b0 = lut + (b.i * LUT_SIZE + g.i) * LUT_SIZE + r.i, *g0 = b0 + LUT_SIZE;
    const device color4 *b1 = b0 + LUT_SIZE * LUT_SIZE, *g1 = b1 + LUT_SIZE;
    const color4 p = b0[0] + (b0[1] - b0[0]) * r.f, q = g0[0] + (g0[1] - g0[0]) * r.f;
    const color4 s = b1[0] + (b1[1] - b1[0]) * r.f, t = g1[0] + (g1[1] - g1[0]) * r.f;
    const color4 low = p + (q - p) * g.f, high = s + (t - s) * g.f;
    return low + (high - low) * b.f;
}

static inline float table(const device float *values, float v) {
    const float p = clamp01(v) * LOOK_STEPS;
    int32_t i = int32_t(p);
    if (i > LOOK_STEPS - 1) i = LOOK_STEPS - 1;
    return values[i] + (values[i + 1] - values[i]) * (p - float(i));
}

// gr_look_apply
static inline float3 apply_look(const device gr_look &look, float3 rgb) {
    if (look.uses_lut) rgb = sample_lut(look.lut, find_node(rgb.r), find_node(rgb.g), find_node(rgb.b)).rgb;
    if (!look.uses_print) return rgb;
    const float shine = 0.64f, black = 0.011f, mute = 0.14f; // gr_engine.c의 PRINT_LIGHT, PRINT_BLACK, PRINT_MUTE
    const float3 light = float3(table(look.light, rgb.r), table(look.light, rgb.g), table(look.light, rgb.b));
    const float high = maxf(light.r, maxf(light.g, light.b)), low = minf(light.r, minf(light.g, light.b));
    const float gray = 0.2126f * light.r + 0.7152f * light.g + 0.0722f * light.b;
    const float keep = high > 0 ? 1 - mute * (high - low) / high : 1;
    for (int c = 0; c < 3; c++) rgb[c] = table(look.shown, metal::precise::sqrt((gray + (light[c] - gray) * keep) * shine + black));
    return rgb;
}

// develop_rows의 뒷부분. 가는 디테일을 살리고 입자와 룩을 입혀 8비트로 바꾼다.
kernel void develop_finish(constant develop_shape &s [[buffer(0)]], const device float4 *strip [[buffer(1)]], device uchar4 *dst [[buffer(2)]],
                           constant float *weights [[buffer(3)]], const device float *grain [[buffer(4)]], const device uint *noises [[buffer(5)]],
                           const device gr_look &look [[buffer(6)]], uint2 at [[thread_position_in_grid]]) {
    const int32_t x = at.x, row = at.y, y = s.first + row;
    const float4 own = strip[(row + s.sharp) * s.width + x];
    float mean = 0;
    for (int32_t i = -s.sharp; i <= s.sharp; i++) {
        const int32_t nx = clampi(x + i, 0, s.width - 1);
        float smoothed = 0;
        for (int32_t k = 0; k <= 2 * s.sharp; k++) smoothed += weights[k] * strip[(row + k) * s.width + nx].a;
        mean += weights[i + s.sharp] * smoothed;
    }
    const float core = 0.006f; // gr_engine.c의 SHARPEN_CORE
    float detail = own.a - mean;
    detail = detail > core ? detail - core : detail < -core ? detail + core : 0;
    float change = s.sharpen * detail;
    if (s.has_grain) {
        const float v = clamp01(own.a);
        change += grain[(y & (GRAIN_TILE - 1)) * GRAIN_TILE + (x & (GRAIN_TILE - 1))] * s.grain * 0.031f * (0.25f + 3 * v * (1 - v)); // GRAIN_STRENGTH
    }
    // 반올림을 흩뜨리는 난수. 적어 둔 곳에서 이 칸까지 밟는다.
    uint noise = noises[y * ((s.width + NOISE_STEP - 1) / NOISE_STEP) + x / NOISE_STEP];
    for (int32_t i = 0; i <= x % NOISE_STEP; i++) {
        noise ^= noise << 13;
        noise ^= noise >> 17;
        noise ^= noise << 5;
    }
    const float round = float(noise >> 8) * (1.0f / 16777216);
    float3 rgb;
    for (int c = 0; c < 3; c++) rgb[c] = clamp01(own[c] + change);
    if (s.has_look) rgb = apply_look(look, rgb);
    uchar4 out = uchar4(0, 0, 0, 255);
    for (int c = 0; c < 3; c++) {
        const float v = rgb[c] * 255;
        out[c] = v >= 254.5f ? 255 : uchar(v + round);
    }
    dst[y * s.width + x] = out;
}

// ---- 촬영 화면 ----

// 촬영 화면에 GR의 색과 고른 룩을 입힌다.
kernel void view_tone(const device gr_view &view [[buffer(0)]], device uchar4 *pixels [[buffer(1)]], constant int32_t &width [[buffer(2)]],
                      uint2 at [[thread_position_in_grid]]) {
    const uchar4 from = pixels[at.y * width + at.x];
    const float3 rgb = float3(view.light[from.r], view.light[from.g], view.light[from.b]);
    const float gray = 0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
    uchar4 to = from;
    for (int c = 0; c < 3; c++) to[c] = view.shown[int32_t(clamp01(gray + (rgb[c] - gray) * 0.67f) * VIEW_STEPS + 0.5f)]; // gr_engine.c의 VIEW_COLOR
    if (view.has_look) {
        const color4 mixed = sample_lut(view.look, view.nodes[to.r], view.nodes[to.g], view.nodes[to.b]) * 255 + 0.5f;
        to.rgb = uchar3(mixed.rgb);
    }
    pixels[at.y * width + at.x] = to;
}
