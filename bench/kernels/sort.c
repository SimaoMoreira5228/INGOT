#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    uint32_t values[8192];
    uint64_t count = n;
    if (count > 8192) {
        count = 8192;
    }
    uint64_t state = 0x12345678u;
    for (uint64_t i = 0; i < count; i++) {
        state = state * 1103515245u + 12345u;
        values[i] = (uint32_t)(state >> 8);
    }
    for (uint64_t i = 0; i < count; i++) {
        uint32_t key = values[i];
        uint64_t j = i;
        while (j > 0 && values[j - 1] > key) {
            values[j] = values[j - 1];
            j--;
        }
        values[j] = key;
    }
    uint64_t acc = 0;
    for (uint64_t i = 0; i < count; i++) {
        acc = acc * 33 + values[i];
    }
    return acc;
}
