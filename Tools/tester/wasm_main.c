// 시험 페이지용 얇은 연결부. 그레이딩 계산은 모두 앱과 공유하는 film_engine.c에 있다.
#include <stdlib.h>

#include "film_engine.h"

static fg_engine *engine;
static fg_rect crop;

int tester_load(const char *cube, int length) {
    fg_engine *next = fg_create(cube, (size_t)length, fg_latest_version());
    if (!next) return 0;
    fg_destroy(engine);
    engine = next;
    return 1;
}

// 결과 픽셀 포인터를 반환한다. 호출자가 free로 해제한다.
uint8_t *tester_render(const uint8_t *src, int width, int height, int scope, unsigned seed) {
    crop = fg_crop(width, height, scope, 0);
    uint8_t *dst = malloc((size_t)crop.width * (size_t)crop.height * 4);
    if (!dst) return NULL;
    fg_job *job = fg_job_create(engine, src, width, height, crop, dst, seed);
    if (!job) {
        free(dst);
        return NULL;
    }
    for (int pass = 0; pass < fg_pass_count(); pass++) fg_run(job, pass, 0, fg_pass_rows(job, pass));
    fg_job_destroy(job);
    return dst;
}

int tester_crop_y(void) { return crop.y; }
int tester_crop_height(void) { return crop.height; }
