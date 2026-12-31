#include <stdint.h>
#include <stdio.h>

struct ptr_double {
    int64_t *p;
    double d;
};

extern int64_t extend_registers(int32_t x);
extern int64_t extend_stack(int32_t x);
extern int64_t extend_indirect(void *fn, int32_t x);
extern int64_t extend_tail(int32_t x);
extern double take_ptr_double(struct ptr_double s);
extern double pass_ptr_double(struct ptr_double s);

#define M (-428304605)
#define X (-7)

// NOTE: the parameters are 64 bits wide to observe the whole register.
int64_t wide_eight(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h) {
    int64_t mixed = (int32_t)(X ^ M);
    return a == M && b == mixed && c == X && d == M && e == mixed && f == X && g == M && h == mixed;
}

int64_t wide_stack(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h,
                   int64_t i, int64_t j) {
    int64_t all = a & b & c & d & e & f & g & h;
    return all == X && i == M && j == (int32_t)(X ^ M);
}

double c_ptr_double(struct ptr_double s) {
    return (double)*s.p + s.d;
}

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

int main(void) {
    volatile int32_t x = X;
    CHECK(extend_registers(x) == 1, 1);
    CHECK(extend_stack(x) == 1, 2);
    CHECK(extend_indirect((void *)&wide_eight, x) == 1, 3);
    CHECK(extend_tail(x) == 1, 4);

    int64_t value = 40;
    struct ptr_double s = {&value, 2.5};
    CHECK(take_ptr_double(s) == 42.5, 5);
    CHECK(pass_ptr_double(s) == 42.5, 6);
    printf("ok\n");
    return 0;
}
