#include "photo_drop.h"

#include <math.h>
#include <string.h>

enum { BUTTON = 28, SETTLED = 24 }; // 버튼의 반지름, 버튼에 들어간 방울의 반지름

static float clamp(float v, float low, float high) { return v < low ? low : v > high ? high : v; }
static float unit(float v) { return clamp(v, 0, 1); }
static float mix(float a, float b, float t) { return a + (b - a) * t; }
static float length(float x, float y) { return sqrtf(x * x + y * y); }

// 두 모양을 액체처럼 잇는 부드러운 합집합. k가 클수록 멀리서부터 붙는다.
static float join(float a, float b, float k) {
    if (k <= 0) return fminf(a, b);
    float h = fmaxf(k - fabsf(a - b), 0) / k;
    return fminf(a, b) - h * h * k / 4;
}

pd_motion pd_move(pd_layout layout, double hung, double flown) {
    // 맺힌 방울은 천천히 커지면서 좌우로 조금 흔들린다.
    double held = flown < 0 ? hung : hung - flown, grown = 1 - exp(-held / 0.4);
    pd_motion m = {
        .x = layout.right + (float)(-60 + 96 * grown + sin(held * 7) * 1.3 * grown), .y = layout.bottom - 44,
        .radius = (float)(10 + 8 * grown), .stretch_x = 1, .stretch_y = 1, .film = 0, .shine = 1, .bounce = 0,
    };
    if (flown < 0) return m;
    if (flown < PD_FLY) {
        float p = (float)(flown / PD_FLY);
        m.x = mix(m.x, layout.button_x, p * p);
        m.y = mix(m.y, layout.button_y, p);
        m.radius = mix(m.radius, SETTLED, p);
        m.stretch_x = 1 + 0.3f * p;
        m.stretch_y = 1 / sqrtf(m.stretch_x);
        m.film = unit(p * 1.6f - 0.5f);
        return m;
    }
    double t = flown - PD_FLY, wave = exp(-t * 8) * cos(t * 22);
    m.x = layout.button_x + (float)(5 * exp(-t * 9) * sin(t * 22));
    m.y = layout.button_y;
    m.radius = SETTLED;
    m.stretch_x = (float)(1 - 0.15 * wave);
    m.stretch_y = (float)(1 + 0.15 * wave);
    m.film = 1;
    m.shine = unit((float)(1 - t * 4));
    m.bounce = (float)(0.12 * exp(-t * 8) * sin(t * 20));
    return m;
}

static const uint8_t *texel(const uint8_t *image, int32_t width, int32_t height, float u, float v) {
    int32_t x = (int32_t)(unit(u) * (float)(width - 1) + 0.5f), y = (int32_t)(unit(v) * (float)(height - 1) + 0.5f);
    return image + ((size_t)y * width + x) * 4;
}

void pd_draw(pd_layout layout, pd_motion motion, pd_images images, float x0, float y0, float scale,
             int32_t width, int32_t first, int32_t last, uint8_t *pixels) {
    const float r = motion.radius, squeeze = fminf(motion.stretch_x, motion.stretch_y);
    const float middle_x = (layout.left + layout.right) / 2, middle_y = (layout.top + layout.bottom) / 2;
    const float half_x = (layout.right - layout.left) / 2, half_y = (layout.bottom - layout.top) / 2;
    // 버튼 안에 다 들어오면 테두리로 번지지 않는다.
    const float pull = 20 * unit((fabsf(motion.x - layout.button_x) - 4) / 40);
    memset(pixels + (size_t)first * width * 4, 0, (size_t)(last - first) * width * 4);

    for (int32_t row = first; row < last; row++) {
        for (int32_t column = 0; column < width; column++) {
            const float x = x0 + ((float)column + 0.5f) / scale, y = y0 + ((float)row + 0.5f) / scale;
            // 방울, 프리뷰, 버튼의 경계까지의 거리. 안쪽은 음수.
            const float dx = (x - motion.x) / motion.stretch_x, dy = (y - motion.y) / motion.stretch_y;
            const float d = length(dx, dy), in_drop = (d - r) * squeeze;
            const float qx = fabsf(x - middle_x) - half_x, qy = fabsf(y - middle_y) - half_y;
            const float in_box = length(fmaxf(qx, 0), fmaxf(qy, 0)) + fminf(fmaxf(qx, qy), 0);
            const float in_button = length(x - layout.button_x, y - layout.button_y) - BUTTON;

            // 프리뷰는 오른쪽으로만 늘어난다.
            const float beyond = x - layout.right, reach = unit((beyond + 16) / 16);
            const float soft = 44 * reach * reach * (3 - 2 * reach);
            const float near = soft <= 0 ? 0 : unit(0.5f - join(in_box, in_drop, soft) * scale)
                * unit(0.5f + (layout.bottom - y) * scale) * unit(1.5f + beyond * scale);
            const float far = unit(0.5f - join(in_button, in_drop, pull) * scale)
                * fmaxf(unit(0.5f + in_button * scale), unit(0.5f - in_drop * scale));
            const float alpha = fmaxf(near, far) * unit(1.5f + in_box * scale);
            if (alpha <= 0) continue;

            // 프리뷰 쪽은 끝 색이 늘어나고, 방울 안에는 찍은 사진이 비친다. 옮겨 가면서 필터 색으로 바뀐다.
            const float nx = dx / r, ny = dy / r, inside = unit((in_box - in_drop) / 24 + 0.5f);
            const uint8_t *plain = texel(images.plain, images.side, images.side, nx / 2 + 0.5f, ny / 2 + 0.5f);
            const uint8_t *film = texel(images.film, images.side, images.side, nx / 2 + 0.5f, ny / 2 + 0.5f);
            const uint8_t *strip = texel(images.strip, images.strip_width, images.strip_height,
                                         1 - fmaxf(beyond, 0) * 0.7f / (half_x / 4), (y - layout.top) / (half_y * 2));
            // 왼쪽 위에서 비추는 빛과 맞은편의 옅은 반사
            const float rim = unit((d / r - 0.7f) / 0.3f), lit = -0.5f * nx - 0.86f * ny;
            const float spot = unit(1 - length((nx + 0.34f) / 0.2f, (ny + 0.5f) / 0.12f));
            const float light = motion.shine * inside
                * (0.4f * rim * fmaxf(lit, 0) + 0.22f * rim * fmaxf(-lit, 0) + 0.55f * spot);
            uint8_t *out = pixels + ((size_t)row * width + column) * 4;
            for (int32_t c = 0; c < 3; c++) {
                float value = mix((float)strip[c], mix((float)plain[c], (float)film[c], motion.film), inside);
                out[c] = (uint8_t)((value + (255 - value) * unit(light)) * alpha + 0.5f);
            }
            out[3] = (uint8_t)(255 * alpha + 0.5f);
        }
    }
}
