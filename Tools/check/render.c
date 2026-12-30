// 앱의 엔진을 명령줄에서 돌린다. engine.py와 compare.js가 컴파일해서 쓴다.
// 사용법: render 룩.cube 긴변 짧은변 (입력.rgba 폭 높이 출력)...  룩 대신 -를 쓰면 색을 바꾸지 않는다(앱의 "LUT 끄기").
// 환경 변수 SOFTEN으로 부드러움을, GRAIN으로 입자의 세기를 바꾼다. 없으면 앱의 기본값.
// 출력: 폭(int32) 높이(int32) RGBA8
#include <stdio.h>
#include <stdlib.h>

#include "film_engine.h"

static void *read_file(const char *path, size_t *size) {
    FILE *file = fopen(path, "rb");
    if (!file) return NULL;
    fseek(file, 0, SEEK_END);
    *size = (size_t)ftell(file);
    rewind(file);
    void *data = malloc(*size);
    if (data && fread(data, 1, *size, file) != *size) { free(data); data = NULL; }
    fclose(file);
    return data;
}

int main(int count, char **args) {
    if (count < 8) return 1;
    size_t size = 0;
    const int neutral = args[1][0] == '-' && !args[1][1];
    char *cube = neutral ? NULL : read_file(args[1], &size);
    fg_engine *engine = cube || neutral ? fg_create(cube, size, fg_latest_version()) : NULL;
    if (!engine) return 2;
    const float soften = getenv("SOFTEN") ? (float)atof(getenv("SOFTEN")) : -1;
    const float grain = getenv("GRAIN") ? (float)atof(getenv("GRAIN")) : -1;
    int long_side = atoi(args[2]), short_side = atoi(args[3]);
    for (int i = 4; i + 3 < count; i += 4) {
        int width = atoi(args[i + 1]), height = atoi(args[i + 2]);
        uint8_t *source = read_file(args[i], &size);
        if (!source || size != (size_t)width * height * 4) return 3;
        fg_rect crop = fg_crop_ratio(width, height, long_side, short_side);
        uint8_t *result = malloc((size_t)crop.width * crop.height * 4);
        fg_job *job = fg_job_create(engine, source, width, height, crop, result, FG_PHOTO_SEED, soften, grain);
        if (!job) return 4;
        for (int pass = 0; pass < fg_pass_count(); pass++) fg_run(job, pass, 0, fg_pass_rows(job, pass));
        fg_job_destroy(job);
        FILE *file = fopen(args[i + 3], "wb");
        if (!file) return 5;
        fwrite(&crop.width, 4, 1, file);
        fwrite(&crop.height, 4, 1, file);
        fwrite(result, 4, (size_t)crop.width * crop.height, file);
        fclose(file);
        free(source);
        free(result);
    }
    fg_destroy(engine);
    free(cube);
    return 0;
}
