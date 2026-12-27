#include <stdint.h>

static uint32_t rotate(uint32_t x, uint32_t count) {
    return (x << count) | (x >> (32 - count));
}

static void quarter(uint32_t x[16], uint32_t a, uint32_t b, uint32_t c, uint32_t d) {
    x[a] += x[b];
    x[d] = rotate(x[d] ^ x[a], 16);
    x[c] += x[d];
    x[b] = rotate(x[b] ^ x[c], 12);
    x[a] += x[b];
    x[d] = rotate(x[d] ^ x[a], 8);
    x[c] += x[d];
    x[b] = rotate(x[b] ^ x[c], 7);
}

uint64_t bench_kernel(uint64_t n) {
    uint32_t input[16] = {0x61707865, 0x3320646e, 0x79622d32, 0x6b206574};
    for (uint32_t i = 0; i < 8; i++) {
        uint32_t byte = 4 * i;
        input[4 + i] = byte | (byte + 1) << 8 | (byte + 2) << 16 | (byte + 3) << 24;
    }
    input[12] = 0;
    input[13] = 0;
    input[14] = 0x4a000000;
    input[15] = 0;

    uint64_t acc = 0;
    for (uint64_t block = 0; block < n; block++) {
        input[12] = (uint32_t)block;
        uint32_t x[16];
        for (uint32_t i = 0; i < 16; i++) {
            x[i] = input[i];
        }
        for (uint32_t round = 0; round < 10; round++) {
            quarter(x, 0, 4, 8, 12);
            quarter(x, 1, 5, 9, 13);
            quarter(x, 2, 6, 10, 14);
            quarter(x, 3, 7, 11, 15);
            quarter(x, 0, 5, 10, 15);
            quarter(x, 1, 6, 11, 12);
            quarter(x, 2, 7, 8, 13);
            quarter(x, 3, 4, 9, 14);
        }
        for (uint32_t i = 0; i < 16; i++) {
            acc = acc * 31 + (uint32_t)(x[i] + input[i]);
        }
    }
    return acc;
}
