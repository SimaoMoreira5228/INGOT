#include <stdint.h>

uint64_t bench_kernel(uint64_t n) {
    uint32_t crc = 0xffffffffu;
    for (uint64_t i = 0; i < n; i++) {
        uint32_t byte = (uint32_t)((i * 131u + 7u) & 255u);
        crc ^= byte;
        for (uint32_t k = 0; k < 8; k++) {
            if (crc & 1u) {
                crc = (crc >> 1) ^ 0xedb88320u;
            } else {
                crc = crc >> 1;
            }
        }
    }
    return (uint64_t)(crc ^ 0xffffffffu);
}
