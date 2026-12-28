// 촬영한 사진을 처리하는 동안 보여 주는 물방울. 프리뷰 오른쪽에 맺혀 있다가, 처리가 끝나면 떨어져 나가
// 찍은 사진 버튼과 합쳐진다. 화면에만 쓰고 저장하는 사진에는 관여하지 않는다.
// 길이는 pt, 시간은 초, 좌표는 화면의 좌상단 원점.
#ifndef PHOTO_DROP_H
#define PHOTO_DROP_H

#include <stdint.h>

#define PD_LEAST 0.3  // 처리가 이보다 빨리 끝나도 맺혀 있는 시간
#define PD_FLY 0.34   // 떨어져서 버튼에 닿을 때까지
#define PD_SETTLE 0.5 // 버튼에 닿은 뒤 출렁임이 멎을 때까지

typedef struct {
    float left, top, right, bottom; // 프리뷰
    float button_x, button_y;       // 찍은 사진 버튼의 중심. 버튼의 반지름은 28이다.
} pd_layout;

typedef struct {
    float x, y, radius;
    float stretch_x, stretch_y;
    float film;   // 필터 색으로 바뀐 정도(0~1)
    float shine;  // 물방울 표면의 빛(0~1)
    float bounce; // 버튼이 커지는 비율
} pd_motion;

// 정사각형 사진 두 장(필터 전, 후)과 프리뷰 오른쪽 끝의 1/8. 모두 RGBA8이고 줄 사이 여백 없음.
typedef struct {
    const uint8_t *plain, *film, *strip;
    int32_t side, strip_width, strip_height;
} pd_images;

// hung: 맺히기 시작한 뒤 지난 시간. flown: 떨어지기 시작한 뒤 지난 시간. 아직 맺혀 있으면 음수.
pd_motion pd_move(pd_layout layout, double hung, double flown);

// 화면의 (x, y)에서 시작하는 width×height 픽셀 가운데 first..<last 행을 그린다. 알파를 곱한 RGBA8.
void pd_draw(pd_layout layout, pd_motion motion, pd_images images, float x, float y, float scale,
             int32_t width, int32_t first, int32_t last, uint8_t *pixels);

#endif
