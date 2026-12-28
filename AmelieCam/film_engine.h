// 아이폰 앱과 PC 검사 도구(Tools/check)가 함께 쓰는 그레이딩 엔진.
// 같은 입력 픽셀이면 어느 기기에서나 같은 출력 바이트가 나오도록 기본 연산만 사용한다.
#ifndef FILM_ENGINE_H
#define FILM_ENGINE_H

#include <stddef.h>
#include <stdint.h>

typedef struct fg_engine fg_engine;
typedef struct fg_job fg_job;

typedef struct {
    int32_t x, y, width, height;
} fg_rect;

// 저장 사진에 쓰는 고정 그레인 시드. 프리뷰만 프레임마다 바꾼다.
#define FG_PHOTO_SEED 1u

// 가장 최신 효과 버전의 번호. 한 번 내보낸 버전의 결과는 바뀌지 않는다.
int32_t fg_latest_version(void);

// .cube 텍스트와 효과 버전으로 엔진 생성. 형식이 잘못됐거나 없는 버전이면 NULL.
fg_engine *fg_create(const char *cube, size_t length, int32_t version);
void fg_destroy(fg_engine *engine);

// long_side:short_side 비율의 중앙 크롭(좌상단 원점). 세로 이미지는 세로가 긴 변이 된다.
fg_rect fg_crop_ratio(int32_t width, int32_t height, int32_t long_side, int32_t short_side);

// src: 크롭 전 RGBA8(Display P3), dst: crop 크기의 RGBA8(Display P3). 줄 사이 여백 없음.
fg_job *fg_job_create(const fg_engine *engine, const uint8_t *src, int32_t width, int32_t height,
                      fg_rect crop, uint8_t *dst, uint32_t seed);
void fg_job_destroy(fg_job *job);

// 0..<fg_pass_count() 순서로 실행한다. 한 패스 안의 행 구간은 병렬 실행할 수 있다.
int32_t fg_pass_count(void);
int32_t fg_pass_rows(const fg_job *job, int32_t pass);
void fg_run(const fg_job *job, int32_t pass, int32_t first, int32_t last);

// ---- 필름 액자 ----
// 중형 필름을 스캔했을 때의 검은 테두리. 저장하는 사진에 두르고 촬영 화면에도 같은 그림을 얹는다.
// 긴 변을 따라 띠를, 짧은 변에는 얇은 선을 두른다. 두께는 모두 사진의 짧은 변에 대한 비율이다.
#define FG_FRAME_BAR 0.0973  // 띠. 393pt 화면에서 32pt
#define FG_FRAME_LINE 0.0122 // 옆선. 393pt 화면에서 4pt. 띠의 안쪽 선도 이 깊이까지만 사진을 덮는다

// 프레임을 두른 크기(full)와 그 안에서 사진이 놓이는 자리. 좌상단 원점.
fg_rect fg_frame_place(int32_t width, int32_t height, int32_t *full_width, int32_t *full_height);
// photo: width×height RGBA8, framed: 프레임을 두른 크기의 RGBA8. 줄 사이 여백 없음.
// photo가 NULL이면 사진 자리를 비운 투명한 그림(알파를 곱한 RGBA)을 만든다. 촬영 화면에 얹는 용도다.
// print: 오른쪽 가장자리의 주황색 글씨, notches: 그 위쪽에 난 작은 홈의 개수.
void fg_frame_draw(const uint8_t *photo, int32_t width, int32_t height, const char *print, int32_t notches,
                   uint8_t *framed);

#endif
