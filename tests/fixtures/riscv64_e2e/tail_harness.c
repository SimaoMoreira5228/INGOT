#include <stdint.h>
#include <stdio.h>

extern int64_t call_tail_sum(int64_t n);
extern int64_t call_is_even(int64_t n);
extern int64_t call_is_odd(int64_t n);
extern int64_t tail8_caller(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
extern double tail8f_caller(double, double, double, double, double, double, double, double);
extern void tail_void(int64_t *p);
extern int64_t apply_tail(void *fn, int64_t x);
extern int64_t call_vm_sum_tail(int64_t n);
extern int64_t call_vm_sum_indirect(void *self, int64_t n);
extern int64_t vm_sum_indirect(void *self, int64_t n, int64_t acc);
extern int64_t c_tail_custom(int64_t x);
extern int64_t call_custom_tail_c(int64_t x);

static int64_t twice(int64_t x) {
    return x * 2;
}

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

extern int64_t framed_tail(int64_t n);

int main(void) {
    CHECK(call_tail_sum(0) == 0, 1);
    CHECK(call_tail_sum(5) == 15, 2);
    CHECK(call_tail_sum(1000000) == 500000500000, 3);
    CHECK(call_is_even(0) == 1, 4);
    CHECK(call_is_even(1) == 0, 5);
    CHECK(call_is_even(1000000) == 1, 6);
    CHECK(call_is_even(1000001) == 0, 7);
    CHECK(call_is_odd(1000001) == 1, 8);
    CHECK(call_is_odd(1000000) == 0, 9);
    CHECK(tail8_caller(1, 2, 3, 4, 5, 6, 7, 8) == 36, 10);
    CHECK(tail8_caller(-1, -2, -3, -4, -5, -6, -7, -8) == -36, 11);
    CHECK(tail8f_caller(1.0, 2.0, 3.0, 4.0, 5.5, 6.5, 7.5, 8.5) == 38.0, 12);
    int64_t value = 0;
    tail_void(&value);
    CHECK(value == 1, 13);
    CHECK(apply_tail((void *)&twice, 21) == 42, 14);
    CHECK(call_vm_sum_tail(1000000) == 500000500000, 15);
    CHECK(call_vm_sum_indirect((void *)&vm_sum_indirect, 1000000) == 500000500000, 16);
    CHECK(c_tail_custom(41) == 42, 17);
    CHECK(call_custom_tail_c(40) == 42, 18);
    if (framed_tail(41) != 41042) return 100;
    printf("ok\n");
    return 0;
}
