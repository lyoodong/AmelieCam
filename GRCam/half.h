// 16비트 실수(IEEE 754 binary16)와 float 사이의 변환. 컴파일러마다 다른 형식을 쓰지 않아 어디서나 결과가 같다.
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

// 0 이상의 수만 넣는다. 가장 가까운 값으로 반올림하고, 너무 크면 표현할 수 있는 가장 큰 값으로 자른다.
static inline uint16_t float_to_half(float v) {
    if (!(v > 0)) return 0;
    if (v >= 65504) return 0x7BFF;
    if (v < 1.0f / 16384) return (uint16_t)(v * 16777216 + 0.5f);
    uint32_t bits;
    memcpy(&bits, &v, sizeof bits);
    return (uint16_t)((bits - (112u << 23) + 0x1000u) >> 13);
}

#endif
