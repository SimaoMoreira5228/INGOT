#include <stdint.h>
#include <stdio.h>

extern uint64_t i64_all(int64_t x);
extern uint32_t i32_all(int32_t x);
extern uint16_t i16_all(int16_t x);
extern uint8_t i8_all(int8_t x);
extern int64_t ptr_ops(void **p, void *a, void *b);

static uint64_t expected_all(uint64_t x, unsigned bits) {
    uint64_t mask = bits == 64 ? ~(uint64_t)0 : (((uint64_t)1 << bits) - 1);
    uint64_t xm = x & mask;
    uint64_t old_add = 10;
    uint64_t mem = (10 + xm) & mask;
    uint64_t old_sub = mem;
    mem = (mem - xm) & mask;
    uint64_t old_xor = mem;
    mem = (mem ^ xm) & mask;
    uint64_t old_or = mem;
    mem = (mem | xm) & mask;
    uint64_t old_and = mem;
    mem = (mem & xm) & mask;
    uint64_t old_xchg = mem;
    mem = xm;
    uint64_t load = mem;
    uint64_t cx1 = mem;
    mem = 10 & mask;
    uint64_t cx2 = mem;
    uint64_t final = mem;
    uint64_t sum = old_add + old_sub + old_xor + old_or + old_and + old_xchg + load + cx1 + cx2 + final;
    return sum & mask;
}

int main(void) {
    if (i64_all(5) != expected_all(5, 64)) return 1;
    if (i64_all(-3) != expected_all(-3, 64)) return 2;
    if (i32_all(5) != (uint32_t)expected_all(5, 32)) return 3;
    if (i32_all(-3) != (uint32_t)expected_all(-3, 32)) return 4;
    if (i16_all(5) != (uint16_t)expected_all(5, 16)) return 5;
    if (i16_all(-3) != (uint16_t)expected_all(-3, 16)) return 6;
    if (i8_all(5) != (uint8_t)expected_all(5, 8)) return 7;
    if (i8_all(-3) != (uint8_t)expected_all(-3, 8)) return 8;
    int a = 0;
    int b = 0;
    void *slot = 0;
    if (ptr_ops(&slot, &a, &b) != 2) return 9;
    if (slot != &b) return 10;
    puts("ok");
    return 0;
}
