// C 엔진에서 가장 무거운 두 가지를 GPU로 계산한다. 계산의 순서와 식을 C와 똑같이 맞춰 결과도 같다.
// 고칠 때는 C도 함께 고친다: gather는 lens_blur.c의 gather_rows, view_tone은 gr_engine.c의 gr_view_run.
#include "engine_shapes.h"

// 계산 순서를 바꾸거나 곱셈과 덧셈을 합치지 않는다.
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)

static inline float clamp01(float v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }
static inline float maxf(float a, float b) { return a > b ? a : b; }

// 둘레의 점들이 저마다의 흐림 원만큼 번져 온 빛을 모은다.
kernel void gather(constant gather_shape &shape [[buffer(0)]], const device float *planes [[buffer(1)]],
                   const device float *reaches [[buffer(2)]], const device offset *offsets [[buffer(3)]],
                   device float4 *blurred [[buffer(4)]], uint2 at [[thread_position_in_grid]]) {
    const float light = 0.75f, lift = 1 + (1 - light) * light; // lens_blur.c의 GLINT
    const int32_t x = at.x, y = at.y, size = shape.plane_size;
    const device float *color = planes + (y + shape.margin) * shape.span + shape.margin + x;
    const device float *depths = color + size * 6, *circles = color + size * 7;
    const float depth = depths[0], own = circles[0], reach = reaches[y / TILE * shape.tiles + x / TILE] + 0.5f;
    float3 sum = 0;
    float total = 0, front = 0;
    for (int32_t k = 0; k < shape.offset_count; k++) {
        const offset o = offsets[k];
        if (!(o.length < reach)) break;
        const int32_t step = o.y * shape.span + o.x;
        const float other = depths[step], wide = circles[step];
        // 뒤에 있는 것은 앞의 선명한 것 위로 번지지 않는다.
        const float behind = clamp01((depth - other) * 25 - 0.25f);
        const float circle = wide > own ? wide + (own - wide) * behind : wide;
        const float cover = clamp01(circle - o.length + 0.5f);
        if (cover <= 0) continue;
        const float least = maxf(circle, 0.56f), weight = cover * o.area / (least * least);
        const device float *from = color + step + (o.area > 1 ? size * 3 : 0);
        sum += float3(from[0], from[size], from[size * 2]) * weight;
        total += weight;
        front += weight * clamp01((other - depth) * 25 - 0.25f);
    }
    const float3 mean = sum / total;
    blurred[y * shape.width + x] = float4(mean * lift / (1 + light * mean), front / total);
}

// 촬영 화면에 GR의 색과 고른 룩을 입힌다.
kernel void view_tone(const device gr_view &view [[buffer(0)]], device uchar4 *pixels [[buffer(1)]], constant int32_t &width [[buffer(2)]],
                      uint2 at [[thread_position_in_grid]]) {
    const uchar4 from = pixels[at.y * width + at.x];
    const float3 rgb = float3(view.light[from.r], view.light[from.g], view.light[from.b]);
    const float gray = 0.2126f * rgb.r + 0.7152f * rgb.g + 0.0722f * rgb.b;
    uchar4 to = from;
    for (int c = 0; c < 3; c++) to[c] = view.shown[int32_t(clamp01(gray + (rgb[c] - gray) * 0.67f) * VIEW_STEPS + 0.5f)]; // gr_engine.c의 VIEW_COLOR
    if (view.has_look) {
        const node r = view.nodes[to.r], g = view.nodes[to.g], b = view.nodes[to.b];
        const device color4 *b0 = view.look + (b.i * LUT_SIZE + g.i) * LUT_SIZE + r.i, *g0 = b0 + LUT_SIZE;
        const device color4 *b1 = b0 + LUT_SIZE * LUT_SIZE, *g1 = b1 + LUT_SIZE;
        const color4 p = b0[0] + (b0[1] - b0[0]) * r.f, q = g0[0] + (g0[1] - g0[0]) * r.f;
        const color4 s = b1[0] + (b1[1] - b1[0]) * r.f, t = g1[0] + (g1[1] - g1[0]) * r.f;
        const color4 low = p + (q - p) * g.f, high = s + (t - s) * g.f;
        const color4 mixed = (low + (high - low) * b.f) * 255 + 0.5f;
        to.rgb = uchar3(mixed.rgb);
    }
    pixels[at.y * width + at.x] = to;
}
