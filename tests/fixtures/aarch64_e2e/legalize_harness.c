#include <stdint.h>
#include <stdio.h>

extern uint64_t wide_call(int64_t x);
extern int64_t checked_trap(int64_t x);
extern int64_t triple_call(int64_t x);

int main(void) {
    unsigned __int128 big = (((unsigned __int128)6692605942ULL) << 64) | 14083847773837265618ULL;
    unsigned __int128 v = big + 7;
    uint64_t expected = (uint64_t)v ^ (uint64_t)(v >> 64);
    if (wide_call(7) != expected) return 1;
    if (checked_trap(-5) != -4) return 2;
    if (checked_trap(12345) != 12346) return 3;
    if (triple_call(10) != 33) return 4;
    if (triple_call(-7) != -18) return 5;
    puts("ok");
    return 0;
}
