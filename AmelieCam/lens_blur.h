// 추정한 거리로 초점 밖을 렌즈처럼 흐린다. 아이폰 앱과 PC 검사 도구가 함께 쓴다.
#ifndef LENS_BLUR_H
#define LENS_BLUR_H

#include <stdint.h>

typedef struct lb_job lb_job;

// 0~1 좌표(좌상단 원점)
typedef struct {
    float x, y;
} lb_point;

// RGBA8 사진을 평균 내어 BGRA8 width×height로 줄인다. 비율이 달라도 꽉 채운다. 거리 추정 모델의 입력을 만든다.
void lb_shrink(const uint8_t *src, int32_t src_width, int32_t src_height,
               uint8_t *dst, int32_t row_bytes, int32_t width, int32_t height);

// RGBA8 사진을 시계 방향으로 90도씩 quarters번 돌린다. 90도나 270도면 dst는 height×width다.
void lb_turn(const uint8_t *src, int32_t width, int32_t height, int32_t quarters, uint8_t *dst);

// src, dst: 같은 크기의 RGBA8. 줄 사이 여백 없음.
// depth: 같은 구도의 거리. 거리의 역수에 비례하고(가까울수록 크고 무한히 멀면 0) 단위는 상관없다.
// focus: 선명해야 하는 곳. 여러 곳이면 그 사이의 거리도 모두 선명하다.
// diopters: focus 가운데 가장 가까운 곳까지의 거리(m)의 역수. 멀리 맞출수록 덜 흐리다.
// subject: 초점이 맞은 물체를 255로 칠한 같은 구도의 그림. 거리와 상관없이 통째로 선명하다. 없으면 NULL.
//          lb_destroy까지 살아 있어야 한다.
lb_job *lb_create(const uint8_t *src, int32_t width, int32_t height,
                  const float *depth, int32_t depth_width, int32_t depth_height,
                  const lb_point *focus, int32_t focus_count, float diopters,
                  const uint8_t *subject, int32_t subject_width, int32_t subject_height, uint8_t *dst);
void lb_destroy(lb_job *job);

// 0..<lb_pass_count() 순서로 실행한다. 한 패스 안의 행 구간은 병렬 실행할 수 있다.
int32_t lb_pass_count(void);
int32_t lb_pass_rows(const lb_job *job, int32_t pass);
void lb_run(const lb_job *job, int32_t pass, int32_t first, int32_t last);

#endif
