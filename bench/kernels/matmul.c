#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    double a[256][256];
    double b[256][256];
    double c[256][256];
    uint64_t dim = n;
    if (dim > 256) {
        dim = 256;
    }
    for (uint64_t i = 0; i < dim; i++) {
        for (uint64_t j = 0; j < dim; j++) {
            a[i][j] = (double)((i * 7 + j) & 63);
            b[i][j] = (double)((i + j * 11) & 31);
            c[i][j] = 0.0;
        }
    }

    for (uint64_t round = 0; round < 8; round++) {
        a[round][round] += 1.0;
        for (uint64_t i = 0; i < dim; i++) {
            for (uint64_t k = 0; k < dim; k++) {
                double scale = a[i][k];
                for (uint64_t j = 0; j < dim; j++) {
                    c[i][j] += scale * b[k][j];
                }
            }
        }
    }

    uint64_t acc = 0;
    for (uint64_t i = 0; i < dim; i++) {
        for (uint64_t j = 0; j < dim; j++) {
            acc = acc * 31 + (uint64_t)c[i][j];
        }
    }
    return acc;
}
