#include <stdint.h>
#include <stdio.h>

extern int64_t loop_uninit(int64_t x);
extern int64_t keep_result(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f);
extern double keep_float(double x);

int main(void) {
    if (loop_uninit(0x12345678) != 0) return 1;
    if (keep_result(1, 2, 3, 4, 5, 6) != 28) return 2;
    if (keep_float(2.5) != 5.0) return 3;
    printf("ok\n");
    return 0;
}
