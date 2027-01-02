// 빛의 양 그대로인 사진을 리코 GR의 기본 색으로 현상한다. 아이폰 앱과 PC 검사 도구(Tools/check)가 함께 쓴다.
// 같은 입력이면 어느 기기에서나 같은 출력 바이트가 나오도록 기본 연산만 사용한다.
#ifndef GR_ENGINE_H
#define GR_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#include "engine_gpu.h"

typedef struct gr_job gr_job;

// 리코의 색 위에 입히는 룩. LUT와 인화지 효과를 따로 켤 수 있다.
typedef struct gr_look gr_look;
// lut: Tools/make_luts.py가 만든 파일의 내용. NULL이면 색을 바꾸지 않는다. 길이가 맞지 않으면 NULL을 돌려준다.
gr_look *gr_look_create(const uint8_t *lut, int32_t length, int32_t uses_print);
void gr_look_destroy(gr_look *look);
// 화면의 값(sRGB 0~1) RGB 하나에 입힌다.
void gr_look_apply(const gr_look *look, float *rgb);

typedef struct {
    float gain;    // 빛의 양에 곱하는 값. 곱한 뒤 1이면 흰색이다.
    float shoulder; // 밝은 곳을 눌러 담는 정도. 0이면 누르지 않는다. 밝은 하늘이 하얗게 날아가지 않게 한다.
    float hdf;     // 하이라이트 확산 필터의 세기. 0이면 끄고 1이면 실제 GR의 HDF와 같다.
    float sharpen; // 가는 디테일을 살리는 정도. 음수면 GR의 기본값을 쓴다.
    float grain;   // 입자의 세기. 0이면 끄고 1이면 중간 밝기에서 화면 값이 3%쯤 흔들린다.
    const gr_look *look; // 마지막에 입히는 룩. NULL이면 리코의 색 그대로다. 작업이 끝날 때까지 지우지 않는다.
} gr_settings;

// src: 선형 sRGB의 RGBA 16비트 실수, dst: 같은 크기의 RGBA8 sRGB. 줄 사이 여백 없음.
gr_job *gr_create(const uint16_t *src, int32_t width, int32_t height, gr_settings settings, uint8_t *dst);
void gr_destroy(gr_job *job);

// 0..<gr_pass_count() 순서로 실행한다. 한 패스 안의 행 구간은 병렬 실행할 수 있다. 할 일이 없는 패스는 행이 0이다.
int32_t gr_pass_count(void);
int32_t gr_pass_rows(const gr_job *job, int32_t pass);
void gr_run(const gr_job *job, int32_t pass, int32_t first, int32_t last);
// 이 패스를 GPU로 대신 계산하는 방법을 steps(GPU_STEP_LIMIT개까지)에 적고 그 수를 돌려준다. 0이면 C로 계산한다.
// src와 dst를 페이지 단위로 잡아야 GPU가 dst에 쓸 수 있다.
int32_t gr_gpu(gr_job *job, int32_t pass, gpu_step *steps);

// 빛의 양의 중간값과 상위 1% 값. 노출을 참고하려고 EXIF에 남긴다.
typedef struct { float middle, high; } gr_levels;
typedef struct { float gain, shoulder; } gr_exposure;

// HDF와 선명도 보정 없이 색만 입힌다. 거리와 물체를 찾는 데 쓰는 그림을 만든다.
void gr_proxy(const uint16_t *src, int32_t width, float gain, uint8_t *dst, int32_t first, int32_t last);
// gr_proxy를 GPU로 계산하는 방법. gain은 계산이 끝날 때까지 살아 있어야 한다. 0을 돌려주면 C로 계산한다.
int32_t gr_proxy_gpu(const uint16_t *src, int32_t width, int32_t height, const float *gain, uint8_t *dst, gpu_step *step);

// 촬영 화면용. 아이폰이 이미 처리한 영상(RGBA8 sRGB)을 GR의 색에 가깝게 바꾼다. gain은 빛의 양에 곱하는 값, shoulder는 밝은 곳을 누르는 정도, fade는 그림자를 드는 정도(0이면 안 듦)다.
// 룩이 있으면 그 위에 입힌다. look은 만들 때만 읽는다.
typedef struct gr_view gr_view;
gr_view *gr_view_create(float gain, float shoulder, float fade, const gr_look *look);
void gr_view_destroy(gr_view *view);
void gr_view_run(const gr_view *view, uint8_t *pixels, int32_t width, int32_t first, int32_t last);
// gr_view가 차지하는 바이트. 통째로 GPU에 넘길 때 쓴다(Engine.metal의 view_tone).
size_t gr_view_size(void);

// 화면의 값(sRGB 0~255) → 빛의 양(0~1)
float gr_light(uint8_t value);

#endif
