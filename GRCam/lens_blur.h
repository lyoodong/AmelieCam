// 추정한 거리로 초점 밖을 렌즈처럼 흐린다. 아이폰 앱과 PC 검사 도구가 함께 쓴다.
#ifndef LENS_BLUR_H
#define LENS_BLUR_H

#include <stddef.h>
#include <stdint.h>

typedef struct lb_job lb_job;

// 0~1 좌표(좌상단 원점)
typedef struct {
    float x, y;
} lb_point;

// RGBA8 사진을 평균 내어 BGRA8 width×height로 줄인다. 비율이 달라도 꽉 채운다. 거리 추정 모델의 입력을 만든다.
void lb_shrink(const uint8_t *src, int32_t src_width, int32_t src_height,
               uint8_t *dst, int32_t row_bytes, int32_t width, int32_t height);

// src, dst: 같은 크기의 선형 sRGB RGBA 16비트 실수. 줄 사이 여백 없음.
// depth: 같은 구도의 거리. 거리의 역수에 비례하고(가까울수록 크고 무한히 멀면 0) 단위는 상관없다.
// focus: 선명해야 하는 곳. 여러 곳이면 그 사이의 거리도 모두 선명하다.
// diopters: focus 가운데 가장 가까운 곳까지의 거리(m)의 역수. 멀리 맞출수록 덜 흐리다.
// strength: 흐림의 세기. 1이면 35mm f/1.0 렌즈, 0.93이면 40mm f/1.4, 0.46이면 28mm f/1.4다(모두 풀프레임).
// subject: 초점이 맞은 물체를 255로 칠한 같은 구도의 그림. 거리와 상관없이 통째로 선명하다. 없으면 NULL.
// src, dst, depth, subject는 lb_destroy까지 살아 있어야 한다.
lb_job *lb_create(const uint16_t *src, int32_t width, int32_t height,
                  const float *depth, int32_t depth_width, int32_t depth_height,
                  const lb_point *focus, int32_t focus_count, float diopters, float strength,
                  const uint8_t *subject, int32_t subject_width, int32_t subject_height, uint16_t *dst);
void lb_destroy(lb_job *job);

// 0..<lb_pass_count() 순서로 실행한다. 한 패스 안의 행 구간은 병렬 실행할 수 있다.
int32_t lb_pass_count(void);
int32_t lb_pass_rows(const lb_job *job, int32_t pass);
void lb_run(lb_job *job, int32_t pass, int32_t first, int32_t last);

// 가장 오래 걸리는 모으기 패스를 GPU로 계산할 때 쓰는 자료(Engine.metal의 gather). 앞의 패스를 모두 실행한 뒤에 읽는다.
// planes와 blurred는 페이지 단위로 잡은 메모리라 GPU가 바로 읽고 쓸 수 있다. 결과는 blurred에 쓴다. 모두 lb_destroy까지 살아 있다.
typedef struct {
    void *data;
    size_t bytes;
} lb_bytes;
typedef struct {
    int32_t width, height;
    lb_bytes shape, planes, reach, offsets, blurred;
} lb_gather;
int32_t lb_gather_pass(void);
lb_gather lb_gather_data(lb_job *job);

#endif
