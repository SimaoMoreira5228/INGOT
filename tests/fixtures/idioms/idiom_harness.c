#include <stdint.h>
#include <stdio.h>

extern uint32_t fill_bytes(int64_t n);
extern int64_t copy_bytes(int64_t n);
extern uint64_t popcount64(uint64_t x);
extern uint32_t popcount32(uint32_t x);
extern uint32_t bswap32(uint32_t x);
extern uint64_t bswap64(uint64_t x);
extern uint32_t crc_byte(uint32_t state, uint32_t byte);
extern uint8_t popcount8(uint8_t x);
extern uint16_t popcount16(uint16_t x);
extern uint16_t bswap16(uint16_t x);

int main(void) {
    if (fill_bytes(8) != 0x41414141u) return 1;
    if (fill_bytes(0) != 0) return 2;
    if (copy_bytes(8) != 72623859790382856ll) return 3;
    if (copy_bytes(0) != 0) return 4;

    if (popcount64(0) != 0) return 5;
    if (popcount64(0xf0f0f0f0f0f0f0f0ull) != 32) return 6;
    if (popcount64(0x8000000000000001ull) != 2) return 7;
    if (popcount32(0x12345678u) != 13) return 8;
    if (popcount32(0xffffffffu) != 32) return 9;
    if (bswap32(0x12345678u) != 0x78563412u) return 10;
    if (bswap64(0x0123456789abcdefull) != 0xefcdab8967452301ull) return 11;
    if (crc_byte(0xffffffffu, 0x61u) != 0x174841bcu) return 12;
    if (crc_byte(0x12345678u, 0x9au) != 0x4e16b702u) return 13;
    if (popcount8(0xa5u) != 4) return 14;
    if (popcount16(0xf0f0u) != 8) return 15;
    if (bswap16(0x1234u) != 0x3412u) return 16;

    puts("ok");
    return 0;
}
