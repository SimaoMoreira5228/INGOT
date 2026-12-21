#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    double a[512];
    double b[512];
    for (uint64_t i = 0; i < 512; i++) {
        a[i] = (double)(i & 255) * 0.5;
        b[i] = (double)((i * 7) & 255) * 0.25;
    }
    double sum = 0.0;
    uint64_t done = 0;
    while (done < n) {
        for (uint64_t i = 0; i < 512; i++) {
            sum += a[i] * b[i];
        }
        done += 512;
    }
    return (uint64_t)(sum * 8.0);
}
