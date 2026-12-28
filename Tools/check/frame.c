// 필름 액자를 검사한다. engine.py가 메모리 검사를 켜고 실행한다.
#include <stdio.h>
#include <stdlib.h>

#include "film_engine.h"

static int failed;
#define CHECK(ok, ...) do { if (!(ok)) { failed = 1; printf(__VA_ARGS__); printf("\n"); } } while (0)

// 회색 사진에 액자를 두르고, 띠와 옆선, 가운데, 촬영 화면에 얹는 그림, 세로 사진이 맞는지 본다.
static void check_frame(int32_t longer, int32_t shorter) {
    size_t count = (size_t)longer * shorter * 4;
    uint8_t *photo = malloc(count);
    int32_t w, h, tall_width, tall_height;
    for (size_t i = 0; i < count; i++) photo[i] = i % 4 == 3 ? 255 : 200;
    fg_rect place = fg_frame_place(longer, shorter, &w, &h);
    fg_frame_place(shorter, longer, &tall_width, &tall_height);
    CHECK(w == tall_height && h == tall_width, "%dx%d: 가로와 세로의 크기가 다르다", longer, shorter);
    size_t full = (size_t)w * h * 4;
    uint8_t *framed = malloc(full), *printed = malloc(full), *overlay = malloc(full), *tall = malloc(full);
    fg_frame_draw(photo, longer, shorter, "", 3, framed);
    fg_frame_draw(photo, longer, shorter, "BDNM  G&R", 3, printed);
    fg_frame_draw(NULL, longer, shorter, "BDNM  G&R", 3, overlay);
    fg_frame_draw(photo, shorter, longer, "", 3, tall);
#define AT(image, x, y) ((image) + ((size_t)(y) * w + (x)) * 4)
    CHECK(AT(framed, 0, h - 1)[0] == 0 && AT(framed, w / 2, place.y - 1)[0] == 0 && AT(framed, w / 2, h - 1)[0] == 0, "%dx%d: 띠가 검지 않다", longer, shorter);
    CHECK(AT(framed, w / 2, h / 2)[0] == 200 && AT(framed, place.x, h / 2)[0] == 200 && AT(framed, w - 1 - place.x, h / 2)[0] == 200, "%dx%d: 사진이 바뀌었다", longer, shorter);
    if (place.x) CHECK(AT(framed, place.x - 1, h / 2)[0] == 0 && AT(framed, w - place.x, h / 2)[0] == 0, "%dx%d: 옆선이 검지 않다", longer, shorter);
    int32_t depth = place.y + (int32_t)(shorter * FG_FRAME_LINE) + 1; // 안쪽 선은 옆선의 두께보다 깊이 들어오지 않는다
    for (int32_t x = w / 4; x < w * 3 / 4; x++) CHECK(AT(framed, x, depth)[0] == 200, "%dx%d: 안쪽 선이 너무 깊다", longer, shorter);
    size_t letters = 0;
    for (int32_t y = 0; y < h; y++) for (int32_t x = 0; x < w; x++) {
        const uint8_t *p = AT(printed, x, y), *o = AT(overlay, x, y);
        int is_photo = x >= place.x && x < w - place.x && y >= place.y && y < h - place.y;
        letters += p[0] != AT(framed, x, y)[0];
        CHECK(p[3] == 255, "%dx%d: 투명한 곳이 있다", longer, shorter);
        for (int32_t c = 0; c < 3; c++) { // 얹은 그림이 저장 사진과 같아야 한다
            int32_t shown = o[c] + ((is_photo ? 200 : 0) * (255 - o[3]) + 127) / 255, gap = shown - p[c];
            CHECK(gap >= -2 && gap <= 2 && o[c] <= o[3], "%dx%d: (%d, %d)에서 화면과 저장 사진이 다르다", longer, shorter, x, y);
        }
        for (int32_t c = 0; c < 4; c++) // 세로 사진은 가로 사진을 오른쪽으로 돌린 것이다
            CHECK(tall[((size_t)x * h + (h - 1 - y)) * 4 + c] == AT(framed, x, y)[c], "%dx%d: 세로 사진의 액자가 다르다", longer, shorter);
        if (failed) { x = w; y = h; }
    }
    CHECK(letters || shorter < 300, "%dx%d: 글씨가 없다", longer, shorter);
    free(photo); free(framed); free(printed); free(overlay); free(tall);
}

int main(void) {
    int32_t sizes[][2] = {{4032, 3024}, {4032, 2268}, {1316, 987}, {1001, 563}, {64, 48}, {16, 9}};
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) check_frame(sizes[i][0], sizes[i][1]);
    return failed;
}
