// 앱의 현상 엔진을 명령줄에서 돌린다. engine.py와 compare.py가 컴파일해서 쓴다.
// 사용법: render 입력.half 폭 높이 출력.rgba [노출 배율] [HDF 세기] [선명도] [입자]
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#include "gr_engine.h"

int main(int count, char **args) {
    if (count < 5) return 1;
    const int width = atoi(args[2]), height = atoi(args[3]);
    const size_t pixels = (size_t)width * (size_t)height;
    uint16_t *source = malloc(pixels * 8);
    uint8_t *result = malloc(pixels * 4);
    FILE *file = fopen(args[1], "rb");
    if (!file || !source || !result || fread(source, 8, pixels, file) != pixels) return 2;
    fclose(file);
    const gr_settings settings = {count > 5 ? (float)atof(args[5]) : 1, count > 6 ? (float)atof(args[6]) : 0,
        count > 7 ? (float)atof(args[7]) : -1, count > 8 ? (float)atof(args[8]) : 0};
    gr_job *job = gr_create(source, width, height, settings, result);
    if (!job) return 3;
    const char *bands = getenv("BAND"); // 앱처럼 나눠 돌려도 결과가 같은지 확인할 때 쓴다
    for (int pass = 0; pass < gr_pass_count(); pass++) {
        const clock_t start = clock();
        const int rows = gr_pass_rows(job, pass), band = bands ? atoi(bands) : 32;
        for (int first = 0; first < rows; first += band) gr_run(job, pass, first, first + band < rows ? first + band : rows);
        if (getenv("TIMES")) fprintf(stderr, "패스 %d %.0fms\n", pass, (double)(clock() - start) * 1000 / CLOCKS_PER_SEC);
    }
    gr_destroy(job);
    file = fopen(args[4], "wb");
    if (!file || fwrite(result, 4, pixels, file) != pixels || fclose(file)) return 4;
    free(source);
    free(result);
    return 0;
}
