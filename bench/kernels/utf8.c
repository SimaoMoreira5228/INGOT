#include <stdint.h>

static uint32_t next(uint32_t *state) {
    *state = *state * 1103515245u + 12345u;
    return *state >> 16;
}

static void fill(uint8_t *buffer, uint32_t size, uint32_t seed) {
    uint32_t state = seed;
    uint32_t used = 0;
    while (used + 4 <= size) {
        uint32_t kind = next(&state) & 7;
        uint32_t value = next(&state);
        if (kind < 3) {
            buffer[used++] = (uint8_t)('a' + value % 26);
        } else if (kind == 3) {
            buffer[used++] = ' ';
        } else if (kind == 4) {
            buffer[used++] = (uint8_t)(0xc2 + value % 30);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
        } else if (kind == 5) {
            buffer[used++] = (uint8_t)(0xe0 + value % 16);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
        } else if (kind == 6) {
            buffer[used++] = (uint8_t)(0xf0 + value % 5);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
            buffer[used++] = (uint8_t)(0x80 + next(&state) % 64);
        } else {
            buffer[used++] = (uint8_t)value;
        }
    }
    while (used < size) {
        buffer[used++] = 0;
    }
}

uint64_t bench_kernel(uint64_t n) {
    uint8_t buffer[65536];
    fill(buffer, 65536, (uint32_t)n);

    uint64_t points = 0;
    uint64_t errors = 0;
    uint64_t words = 0;
    uint64_t total = 0;
    for (uint64_t round = 0; round < n; round++) {
        buffer[(round * 131) & 65535] = (uint8_t)round;
        uint32_t i = 0;
        uint32_t inside = 0;
        while (i < 65536) {
            uint32_t lead = buffer[i];
            uint32_t length;
            uint32_t point;
            uint32_t lowest;
            if (lead < 0x80) {
                length = 1;
                point = lead;
                lowest = 0;
            } else if ((lead & 0xe0) == 0xc0) {
                length = 2;
                point = lead & 0x1f;
                lowest = 0x80;
            } else if ((lead & 0xf0) == 0xe0) {
                length = 3;
                point = lead & 0x0f;
                lowest = 0x800;
            } else if ((lead & 0xf8) == 0xf0) {
                length = 4;
                point = lead & 0x07;
                lowest = 0x10000;
            } else {
                errors++;
                i++;
                continue;
            }
            if (i + length > 65536) {
                errors++;
                break;
            }
            uint32_t k = 1;
            while (k < length && (buffer[i + k] & 0xc0) == 0x80) {
                point = point << 6 | (buffer[i + k] & 0x3f);
                k++;
            }
            if (k < length || point < lowest || point > 0x10ffff || (point >= 0xd800 && point <= 0xdfff)) {
                errors++;
                i++;
                continue;
            }
            points++;
            total += point;
            if (point == ' ' || point == '\n' || point == 0) {
                inside = 0;
            } else if (!inside) {
                inside = 1;
                words++;
            }
            i += length;
        }
    }
    return total ^ (points << 40) ^ (errors << 20) ^ words;
}
