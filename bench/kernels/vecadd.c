#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    int32_t buf[65536];
    uint64_t count = n;
    if (count > 65536u) {
        count = 65536u;
    }
    for (uint64_t i = 0; i < count; i++) {
        buf[i] = 5;
    }
    int32_t sum = 0;
    for (uint64_t i = 0; i < count; i++) {
        int32_t v = buf[i] * 3 + 7;
        buf[i] = v;
        sum += v;
    }
    return (uint64_t)(uint32_t)sum * 1000000007ull + (uint64_t)(uint32_t)buf[0];
}
