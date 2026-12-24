#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    uint64_t sum = 0;
    for (uint64_t i = 1; i <= n; i++) {
        sum += i ^ (sum >> 7);
    }
    return sum;
}
