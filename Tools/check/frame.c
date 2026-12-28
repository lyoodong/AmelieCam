// 저장 사진의 검은 프레임을 검사한다. engine.py가 메모리 검사를 켜고 실행한다.
#include <stdio.h>
#include <stdlib.h>

#include "film_engine.h"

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

int main(void) {
    int32_t sizes[][2] = {{4032, 3024}, {4032, 2268}, {1001, 563}, {64, 48}, {16, 9}};
    for (size_t i = 0; i < sizeof sizes / sizeof sizes[0]; i++) check_frame(sizes[i][0], sizes[i][1]);
    return failed;
}
