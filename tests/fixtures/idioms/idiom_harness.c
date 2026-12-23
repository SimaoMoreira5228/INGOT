#include <stdint.h>
#include <stdio.h>

extern uint32_t fill_bytes(int64_t n);
extern int64_t copy_bytes(int64_t n);

int main(void) {
    if (fill_bytes(8) != 0x41414141u) return 1;
    if (fill_bytes(0) != 0) return 2;
    if (copy_bytes(8) != 72623859790382856ll) return 3;
    if (copy_bytes(0) != 0) return 4;
    puts("ok");
    return 0;
}
