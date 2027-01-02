// C 엔진과 Engine.metal이 함께 읽는 자료의 모양. 앱의 다른 코드에서는 쓰지 않는다.
#ifndef ENGINE_SHAPES_H
#define ENGINE_SHAPES_H

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef metal::float4 color4;
#else
#include <stdint.h>
// RGB를 한꺼번에 계산하는 묶음. 넷째 값은 쓰지 않는다. 값마다 하는 계산은 하나씩 할 때와 같아 결과도 같다.
typedef float color4 __attribute__((vector_size(16)));
#endif

enum { LUT_SIZE = 33, LUT_NODES = LUT_SIZE * LUT_SIZE * LUT_SIZE, VIEW_STEPS = 4096, LOOK_STEPS = 1024 };

// 0~1의 값이 LUT의 어느 칸에 있는지
typedef struct {
    int32_t i;
    float f;
} node;

// 필름과 인화지
struct gr_look {
    int32_t uses_lut, uses_print;
    color4 lut[LUT_NODES];        // R이 가장 빠르게 변한다
    float light[LOOK_STEPS + 1];  // 화면의 값 → 빛의 양
    float shown[LOOK_STEPS + 1];  // 빛의 양의 제곱근 → 화면의 값
};

// 촬영 화면의 색
struct gr_view {
    float light[256];
    uint8_t shown[VIEW_STEPS + 1]; // 빛의 양 → 화면의 값
    int32_t has_look;
    color4 look[LUT_NODES]; // LUT와 인화지를 합쳐 둔 표. 프레임마다 따로 계산하면 느리다
    node nodes[256];        // 화면의 값 0~255가 표의 어느 칸에 있는지
};

// 사진의 색과 HDF
enum { GRAIN_TILE = 1024, NOISE_STEP = 16 };
typedef struct {
    int32_t width, height, factor, gw, gh, vw, vh;
    int32_t narrow, sharp;      // 가장 좁은 번짐과 선명도 보정의 반지름
    int32_t top, first;         // 이번에 현상하는 첫 줄, 이번에 마무리하는 첫 줄
    int32_t has_grain, has_look;
    float gain, shoulder, hdf, kept, sharpen, grain; // kept: 번지지 않고 남는 빛
    float part[4];              // 번짐마다 빛의 몫
} develop_shape;

// 빛을 가로나 세로로 번지게 하는 일
typedef struct {
    int32_t width, height, radius, vertical;
} spread_shape;

// 흐림에 쓰는 사진과 그림의 크기, 정해진 초점
typedef struct {
    int32_t width, height, factor, gw, gh;
    int32_t map_width, map_height, subject_width, subject_height; // 물체가 없으면 subject_width가 0이다
    float highest, near_edge, far_edge, strength, radius;
} blur_shape;

// 흐림을 모을 때 살펴보는 이웃
typedef struct {
    int32_t x, y;
    float length, area; // area: 이 점 하나가 대신하는 픽셀 수
} offset;

// 흐림을 모으는 데 쓰는 자료의 크기
enum { TILE = 16 };
typedef struct {
    int32_t width, height;  // 축소한 사진
    int32_t tiles;          // 한 줄의 타일 수
    int32_t span, margin;   // 면의 한 줄 길이, 둘레에 두른 폭
    int32_t plane_size;     // 면 하나의 크기
    int32_t offset_count;
} gather_shape;

#endif
