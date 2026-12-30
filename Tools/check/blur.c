// 앱의 배경 흐림을 명령줄에서 돌린다. engine.py가 컴파일해서 쓴다.
// 사용법: blur 입력.half 폭 높이 거리.f32 폭 높이 출력.half 초점x 초점y [초점x 초점y]...
// 환경 변수 STRENGTH는 흐림의 세기. 없으면 1.
// 환경 변수 DIOPTERS는 초점까지의 거리(m)의 역수. 없으면 1.
// 환경 변수 SUBJECT에 입력과 같은 크기의 물체 그림(1바이트 회색)을 주면 그 물체를 통째로 선명하게 둔다.
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#include "lens_blur.h"

static void *read_file(const char *path, size_t size) {
    FILE *file = fopen(path, "rb");
    void *data = malloc(size);
    if (!file || !data || fread(data, 1, size, file) != size) exit(3);
    fclose(file);
    return data;
}

int main(int count, char **args) {
    if (count < 10 || count % 2) return 1;
    int width = atoi(args[2]), height = atoi(args[3]), depth_width = atoi(args[5]), depth_height = atoi(args[6]);
    size_t size = (size_t)width * (size_t)height * 8;
    uint16_t *source = read_file(args[1], size), *result = malloc(size);
    float *depth = read_file(args[4], (size_t)depth_width * (size_t)depth_height * sizeof(float));
    int points = (count - 8) / 2;
    lb_point *focus = malloc((size_t)points * sizeof(lb_point));
    for (int i = 0; i < points; i++) focus[i] = (lb_point){(float)atof(args[8 + i * 2]), (float)atof(args[9 + i * 2])};
    uint8_t *subject = getenv("SUBJECT") ? read_file(getenv("SUBJECT"), size / 8) : NULL;
    clock_t start = clock();
    lb_job *job = lb_create(source, width, height, depth, depth_width, depth_height, focus, points,
                            getenv("DIOPTERS") ? (float)atof(getenv("DIOPTERS")) : 1,
                            getenv("STRENGTH") ? (float)atof(getenv("STRENGTH")) : 1,
                            subject, width, height, result);
    if (!job) return 4;
    fprintf(stderr, "준비 %.0fms", (double)(clock() - start) * 1000 / CLOCKS_PER_SEC);
    for (int pass = 0; pass < lb_pass_count(); pass++) {
        start = clock();
        lb_run(job, pass, 0, lb_pass_rows(job, pass));
        fprintf(stderr, ", 패스 %d %.0fms", pass, (double)(clock() - start) * 1000 / CLOCKS_PER_SEC);
    }
    fprintf(stderr, "\n");
    lb_destroy(job);
    FILE *file = fopen(args[7], "wb");
    if (!file || fwrite(result, 1, size, file) != size || fclose(file)) return 5;
    free(source);
    free(result);
    free(depth);
    free(focus);
    free(subject);
    return 0;
}
