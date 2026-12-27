#include <stdint.h>

struct Op {
    uint8_t code;
    uint8_t a;
    uint8_t b;
    uint8_t c;
};

uint64_t bench_kernel(uint64_t n) {
    struct Op program[512];
    uint64_t r[16];
    uint64_t memory[256];
    uint64_t seed = n ^ 0x2545f4914f6cdd1dull;
    for (uint32_t i = 0; i < 512; i++) {
        seed = seed * 6364136223846793005ull + 1442695040888963407ull;
        program[i].code = (uint8_t)((seed >> 40) & 31);
        program[i].a = (uint8_t)((seed >> 45) & 15);
        program[i].b = (uint8_t)((seed >> 49) & 15);
        program[i].c = (uint8_t)((seed >> 53) & 15);
    }
    for (uint32_t i = 0; i < 16; i++) {
        r[i] = (i + 1) * 0x9e3779b97f4a7c15ull + n;
    }
    for (uint32_t i = 0; i < 256; i++) {
        memory[i] = i * n;
    }

    uint32_t pc = 0;
    for (uint64_t step = 0; step < n; step++) {
        struct Op op = program[pc];
        pc = (pc + 1) & 511;
        switch (op.code) {
        case 0:
            r[op.a] = r[op.b] + r[op.c];
            break;
        case 1:
            r[op.a] = r[op.b] - r[op.c];
            break;
        case 2:
            r[op.a] = r[op.b] * (r[op.c] | 1);
            break;
        case 3:
            r[op.a] = r[op.b] ^ r[op.c];
            break;
        case 4:
            r[op.a] = r[op.b] & (r[op.c] | 0xff);
            break;
        case 5:
            r[op.a] = r[op.b] | (r[op.c] >> 32);
            break;
        case 6:
            r[op.a] = r[op.b] << (r[op.c] & 31);
            break;
        case 7:
            r[op.a] = r[op.b] >> (r[op.c] & 31);
            break;
        case 8:
            r[op.a] = (r[op.b] << 17) | (r[op.b] >> 47);
            break;
        case 9:
            r[op.a] += step;
            break;
        case 10:
            r[op.a] = memory[r[op.b] & 255];
            break;
        case 11:
            memory[r[op.b] & 255] = r[op.a];
            break;
        case 12:
            if (r[op.a] & 1) {
                pc = (pc + op.b) & 511;
            }
            break;
        case 13:
            if (r[op.a] < r[op.b]) {
                pc = (pc + op.c) & 511;
            }
            break;
        case 14:
            r[op.a] = r[op.b] < r[op.c] ? r[op.b] : r[op.c];
            break;
        case 15:
            r[op.a] = r[op.b] > r[op.c] ? r[op.b] : r[op.c];
            break;
        case 16:
            r[op.a] = r[op.b] / ((r[op.c] & 1023) + 1);
            break;
        case 17:
            r[op.a] = r[op.b] % ((r[op.c] & 1023) + 3);
            break;
        case 18:
            r[op.a] = ~r[op.b];
            break;
        case 19:
            r[op.a] = 0 - r[op.b];
            break;
        case 20:
            r[op.a] = r[op.b] + op.c * 0x1234567ull;
            break;
        case 21:
            r[op.a] = (uint64_t)(int64_t)(int32_t)r[op.b];
            break;
        case 22:
            r[op.a] = (uint8_t)r[op.b] + (uint16_t)r[op.c];
            break;
        case 23:
            r[op.a] = r[op.b] == r[op.c];
            break;
        case 24:
            r[op.a] ^= r[op.a] >> 29;
            break;
        case 25:
            r[op.a] = r[op.b] * 0xbf58476d1ce4e5b9ull;
            break;
        case 26:
            memory[op.b * 16 + op.c] += r[op.a];
            break;
        case 27:
            r[op.a] = memory[op.b * 16 + op.c];
            break;
        case 28:
            r[op.a] = (r[op.b] >> 32) * (r[op.c] >> 32);
            break;
        case 29:
            r[op.a] = r[op.b] + (r[op.c] << 3);
            break;
        case 30:
            r[op.a] = r[op.a] + r[op.b] * r[op.c] + 1;
            break;
        default:
            r[op.a] = r[op.b] + pc;
            break;
        }
    }

    uint64_t acc = 0;
    for (uint32_t i = 0; i < 16; i++) {
        acc = acc * 1099511628211ull ^ r[i];
    }
    for (uint32_t i = 0; i < 256; i++) {
        acc = acc * 1099511628211ull ^ memory[i];
    }
    return acc;
}
