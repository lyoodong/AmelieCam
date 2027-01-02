// 16비트 실수(IEEE 754 binary16)를 float으로 바꾼다. 컴파일러마다 다른 형식을 쓰지 않아 어디서나 결과가 같다.
#ifndef HALF_H
#define HALF_H

#include <stdint.h>
#include <string.h>

static inline float half_to_float(uint16_t h) {
    const uint32_t sign = (uint32_t)(h & 0x8000u) << 16, exponent = (h >> 10) & 0x1Fu, fraction = h & 0x3FFu;
    if (exponent == 0) { // 0과 아주 작은 수
        const float v = (float)fraction * (1.0f / 16777216);
        return sign ? -v : v;
    }
    const uint32_t bits = sign | (exponent == 31 ? 0x7F800000u : (exponent + 112) << 23) | fraction << 13;
    float v;
    memcpy(&v, &bits, sizeof v);
    return v;
}

#endif
