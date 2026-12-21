#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    uint64_t x = 0x9e3779b97f4a7c15ull;
    for (uint64_t i = 0; i < n; i++) {
        x ^= x >> 33;
        x *= 0xff51afd7ed558ccdull;
        x ^= x >> 33;
        x = (x << 27) | (x >> 37);
        x += i;
    }
    return x;
}
