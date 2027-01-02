// C 엔진의 패스를 GPU로 대신 계산할 때 쓰는 자료. 계산식은 Engine.metal에 있고, 실행은 앱의 GPUEngine.swift가 맡는다.
#ifndef ENGINE_GPU_H
#define ENGINE_GPU_H

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

enum { GPU_PAGE = 16384, GPU_MEMORY_LIMIT = 12, GPU_STEP_LIMIT = 80 };

// 페이지 단위로 잡은 메모리는 GPU가 복사하지 않고 바로 읽고 쓴다. 아니면 복사해서 읽기만 한다.
typedef struct {
    const void *data;
    size_t bytes;
} gpu_memory;

// Engine.metal의 함수 하나를 width×height번 실행한다. memory의 순서가 곧 buffer 번호다.
typedef struct {
    const char *kernel;
    int32_t width, height, count;
    gpu_memory memory[GPU_MEMORY_LIMIT];
} gpu_step;

static inline int gpu_can_write(const void *data) { return (uintptr_t)data % GPU_PAGE == 0; }
static inline void *gpu_pages(size_t bytes) { return aligned_alloc(GPU_PAGE, (bytes + GPU_PAGE - 1) / GPU_PAGE * GPU_PAGE); }

#endif
