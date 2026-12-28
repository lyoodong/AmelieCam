// 저장 사진의 검은 프레임과 촬영 화면의 물방울을 검사한다. engine.py가 메모리 검사를 켜고 실행한다.
#include <stdio.h>
#include <stdlib.h>

#include "film_engine.h"
#include "photo_drop.h"

static int failed;
#define CHECK(ok, ...) do { if (!(ok)) { failed = 1; printf(__VA_ARGS__); printf("\n"); } } while (0)

// 회색 사진에 프레임을 둘러 띠, 사라지는 끝, 가운데를 확인하고, 세로 사진은 가로 사진을 돌린 것과 같은지 본다.
static void check_frame(int32_t longer, int32_t shorter) {
    size_t count = (size_t)longer * shorter * 4;
    uint8_t *photo = malloc(count), *framed[2];
    int32_t full[2][2];
    for (size_t i = 0; i < count; i++) photo[i] = i % 4 == 3 ? 255 : 200;
    fg_rect place = {0, 0, 0, 0};
    for (int turned = 0; turned < 2; turned++) {
        int32_t width = turned ? shorter : longer, height = turned ? longer : shorter;
        fg_rect r = fg_frame_place(width, height, &full[turned][0], &full[turned][1]);
        if (!turned) place = r;
        framed[turned] = malloc((size_t)full[turned][0] * full[turned][1] * 4);
        fg_frame_draw(photo, width, height, framed[turned]);
    }
    int32_t w = full[0][0], h = full[0][1];
    CHECK(w == full[1][1] && h == full[1][0], "%dx%d: 가로와 세로의 프레임 크기가 다르다", longer, shorter);
#define AT(x, y) (framed[0] + ((size_t)(y) * w + (x)) * 4)
    CHECK(AT(0, 0)[0] == 0 && AT(w / 2, place.y - 1)[0] == 0 && AT(w / 2, h - 1)[0] == 0 && AT(0, 0)[3] == 255, "%dx%d: 띠가 검지 않다", longer, shorter);
    CHECK(AT(w / 2, h / 2)[0] == 200 && AT(place.x, h / 2)[0] == 200, "%dx%d: 사진이 바뀌었다", longer, shorter);
    for (int32_t y = place.y + 1; y < h / 2; y++) CHECK(AT(w / 2, y)[0] >= AT(w / 2, y - 1)[0], "%dx%d: 끝이 고르게 밝아지지 않는다", longer, shorter);
    for (int32_t y = 0; y < h; y++) for (int32_t x = 0; x < w; x++)
        if (AT(x, y)[0] != framed[1][((size_t)x * h + y) * 4]) { CHECK(0, "%dx%d: 세로 사진의 프레임이 다르다", longer, shorter); x = w; y = h; }
    free(photo); free(framed[0]); free(framed[1]);
}

// 맺힐 때부터 버튼에 들어갈 때까지 그려 보고, 움직임이 끊기지 않고 알파를 넘는 색이 없는지 본다.
static void check_drop(float left, float right, float bottom) {
    enum { SIDE = 144, STRIP_W = 128, STRIP_H = 640, SCALE = 3 };
    pd_layout layout = {left, 32, right, bottom, right + 130, bottom - 28};
    float x = right - 2, y = bottom - 106;
    int32_t width = (int32_t)((layout.button_x + 48 - x) * SCALE), height = (int32_t)((bottom + 32 - y) * SCALE);
    uint8_t *plain = malloc(SIDE * SIDE * 4), *strip = malloc(STRIP_W * STRIP_H * 4), *pixels = malloc((size_t)width * height * 4);
    for (int i = 0; i < SIDE * SIDE * 4; i++) plain[i] = (uint8_t)(i * 7);
    for (int i = 0; i < STRIP_W * STRIP_H * 4; i++) strip[i] = (uint8_t)(i * 5);
    pd_images images = {plain, plain, strip, SIDE, STRIP_W, STRIP_H};
    const double fall = 1.0, end = fall + PD_FLY + PD_SETTLE;
    pd_motion last = pd_move(layout, 0, -1);
    for (int frame = 0; frame <= (int)(end * 60); frame++) {
        double t = frame / 60.0;
        pd_motion m = pd_move(layout, t, t < fall ? -1 : t - fall);
        CHECK(m.x - last.x < 30 && last.x - m.x < 30 && m.radius - last.radius < 3, "물방울이 %.2f초에 튄다", t);
        last = m;
        for (int32_t row = 0; row < height; row += 16) pd_draw(layout, m, images, x, y, SCALE, width, row, row + 16 < height ? row + 16 : height, pixels);
        for (size_t i = 0; i < (size_t)width * height * 4; i += 4)
            if (pixels[i] > pixels[i + 3] || pixels[i + 1] > pixels[i + 3] || pixels[i + 2] > pixels[i + 3]) { CHECK(0, "물방울 색이 알파를 넘는다 (%.2f초)", t); break; }
    }
    CHECK(last.film == 1 && last.x - layout.button_x < 1 && layout.button_x - last.x < 1 && last.bounce < 0.01f, "물방울이 버튼에서 멎지 않는다");
    free(plain); free(strip); free(pixels);
}

int main(void) {
    int32_t sizes[][2] = {{4032, 3024}, {4032, 2268}, {1001, 563}, {64, 48}, {16, 9}};
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) check_frame(sizes[i][0], sizes[i][1]);
    check_drop(132, 569, 361);
    check_drop(59, 642, 361);
    return failed;
}
