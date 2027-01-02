// 촬영 화면에서 미리 구한 거리를 찍힌 사진에 맞춘다. 두 그림이 얼마나 움직였고 얼마나 같은지 찾는다.
#ifndef FRAME_MATCH_H
#define FRAME_MATCH_H

#include <stdint.h>

// 견주는 그림의 크기. 세워 찍으면 가로와 세로를 바꾼다.
enum { FM_LONG = 160, FM_SHORT = 120 };

typedef struct {
    // 사진의 (x, y)가 촬영 화면의 어디인지. 둘 다 0~1 좌표다: x' = map[0]x + map[1]y + map[2], y' = map[3]x + map[4]y + map[5]
    float map[6];
    float shift; // 사진의 귀퉁이가 가장 많이 움직인 거리(0~1)
    float alike; // 맞춘 뒤 두 그림이 같은 정도. 1이면 똑같고 0이면 상관이 없다
    float worst; // 사진을 나눈 칸 가운데 가장 다른 곳의 같은 정도. 피사체만 움직이면 이 값이 낮다
} fm_match;

// photo와 frame은 같은 크기의 회색 그림(0~1)이다. 밝기와 대비는 달라도 된다. 메모리가 모자라면 0을 돌려준다.
int32_t fm_find(const float *photo, const float *frame, int32_t width, int32_t height, fm_match *match);

// 촬영 화면의 거리를 사진의 자리로 옮긴다. 촬영 화면 밖이던 곳은 가장자리의 값을 쓴다. 행 구간은 병렬 실행할 수 있다.
void fm_move(const float *depth, int32_t width, int32_t height, const fm_match *match, float *moved, int32_t first, int32_t last);

#endif
