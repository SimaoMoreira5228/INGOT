#include <stdarg.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

extern double f64ops(double a, double b);
extern float f32ops(float a, float b);
extern int64_t fcmp_oeq(double a, double b);
extern int64_t fcmp_one(double a, double b);
extern int64_t fcmp_ne(double a, double b);
extern int64_t fcmp_olt(double a, double b);
extern int64_t fcmp_ole(double a, double b);
extern int64_t fcmp_ogt(double a, double b);
extern int64_t fcmp_oge(double a, double b);
extern int64_t fcmp_ord(double a, double b);
extern int64_t fcmp_uno(double a, double b);
extern int64_t fcmp32_olt(float a, float b);
extern int64_t fcmp32_eq(float a, float b);
extern int64_t fcmp32_one(float a, float b);
extern double conv_i64_f64(int64_t x);
extern double conv_u64_f64(uint64_t x);
extern double conv_i32_f64(int32_t x);
extern double conv_i8_f64(int8_t x);
extern int64_t conv_f64_i64(double x);
extern int64_t conv_f64_u64(double x);
extern uint32_t conv_f64_i32(double x);
extern uint16_t conv_f64_i16(double x);
extern float conv_f64_f32(double x);
extern double conv_f32_f64(float x);
extern int64_t conv_bitcast_f2i(double x);
extern double conv_bitcast_i2f(int64_t x);
extern int32_t conv_bitcast_f32(float x);
extern float conv_bitcast_i2f32(int32_t x);
extern double select_f64(int64_t c, double a, double b);
extern double args8f(double, double, double, double, double, double, double, double);
extern double mixed(int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double);
extern double float_mem(uint8_t *p, double a, float b);

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

extern double many_args(int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double, int64_t, double);

struct mixed { int64_t a; double b; };
extern struct mixed make_mixed(int64_t, double);

struct triple { float a, b, c; };
struct wide { int64_t a, b, c; };
struct pair { int64_t a, b; };
extern struct triple keep_triple(struct triple);
extern struct wide keep_wide(int64_t, struct wide);
extern struct pair late_pair(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, struct pair, int64_t);
extern struct wide through_structs(struct wide, struct pair);

extern double call_variadic(double, int64_t, double);

double sum_variadic(int count, ...) {
    va_list args;
    va_start(args, count);
    double first = va_arg(args, double);
    int64_t second = va_arg(args, int64_t);
    double third = va_arg(args, double);
    va_end(args);
    return count + first * 100 + (double)second * 10 + third;
}

extern int64_t add_variadic(int64_t, ...);
__thread int64_t outside_thread = 100;
extern int64_t bump_per_thread(void);
extern float sum_triples(int64_t, ...);
extern uint64_t shift_by_zero(uint32_t);

int main(void) {
    CHECK(f64ops(3.0, 2.0) == 2.0, 1);
    CHECK(f64ops(1.5, 0.5) == 0.5, 2);
    CHECK(f32ops(4.0f, 2.0f) == 1.0f, 3);
    CHECK(f32ops(-2.0f, 3.0f) == 4.5f, 4);
    double nan = NAN;
    CHECK(fcmp_oeq(1, 2) == 0, 5);
    CHECK(fcmp_oeq(2, 2) == 1, 6);
    CHECK(fcmp_oeq(nan, 1) == 0, 7);
    CHECK(fcmp_one(1, 2) == 1, 8);
    CHECK(fcmp_one(2, 2) == 0, 9);
    CHECK(fcmp_one(nan, 1) == 0, 10);
    CHECK(fcmp_ne(1, 2) == 1, 11);
    CHECK(fcmp_ne(2, 2) == 0, 12);
    CHECK(fcmp_ne(nan, 1) == 1, 13);
    CHECK(fcmp_olt(1, 2) == 1, 14);
    CHECK(fcmp_olt(2, 1) == 0, 15);
    CHECK(fcmp_olt(nan, 1) == 0, 16);
    CHECK(fcmp_olt(1, nan) == 0, 17);
    CHECK(fcmp_ole(2, 2) == 1, 18);
    CHECK(fcmp_ole(1, 2) == 1, 19);
    CHECK(fcmp_ole(nan, 1) == 0, 20);
    CHECK(fcmp_ogt(2, 1) == 1, 21);
    CHECK(fcmp_ogt(1, 2) == 0, 22);
    CHECK(fcmp_ogt(nan, 1) == 0, 23);
    CHECK(fcmp_oge(2, 2) == 1, 24);
    CHECK(fcmp_oge(1, 2) == 0, 25);
    CHECK(fcmp_oge(nan, 1) == 0, 26);
    CHECK(fcmp_ord(1, 2) == 1, 27);
    CHECK(fcmp_ord(nan, 1) == 0, 28);
    CHECK(fcmp_uno(nan, 1) == 1, 29);
    CHECK(fcmp_uno(1, 2) == 0, 30);
    CHECK(fcmp32_olt(1.0f, 2.0f) == 1, 31);
    CHECK(fcmp32_olt(nan, 2.0f) == 0, 32);
    CHECK(fcmp32_eq(2.0f, 2.0f) == 1, 33);
    CHECK(fcmp32_eq(nan, 2.0f) == 0, 34);
    CHECK(fcmp32_one(1.0f, 2.0f) == 1, 35);
    CHECK(fcmp32_one(nan, 2.0f) == 0, 36);
    CHECK(conv_i64_f64(-5) == -5.0, 37);
    CHECK(conv_u64_f64(UINT64_MAX) == (double)UINT64_MAX, 38);
    CHECK(conv_i32_f64(-123456) == -123456.0, 39);
    CHECK(conv_i8_f64(-5) == -5.0, 40);
    CHECK(conv_f64_i64(-42.9) == -42, 41);
    CHECK(conv_f64_u64(42.9) == 42, 42);
    CHECK(conv_f64_u64(1.0e19) == (uint64_t)1.0e19, 43);
    CHECK(conv_f64_i32(-123.75) == (uint32_t)(int32_t)-123, 44);
    CHECK(conv_f64_i16(-300.5) == (uint16_t)(int16_t)-300, 45);
    CHECK(conv_f64_f32(1.5) == 1.5f, 46);
    CHECK(conv_f32_f64(0.25f) == 0.25, 47);
    {
        double d = -1.5;
        int64_t bits;
        memcpy(&bits, &d, 8);
        CHECK(conv_bitcast_f2i(d) == bits, 48);
        double back;
        memcpy(&back, &bits, 8);
        CHECK(conv_bitcast_i2f(bits) == back, 49);
        float f = 1.5f;
        int32_t fbits;
        memcpy(&fbits, &f, 4);
        CHECK(conv_bitcast_f32(f) == fbits, 50);
        float backf;
        memcpy(&backf, &fbits, 4);
        CHECK(conv_bitcast_i2f32(fbits) == backf, 51);
    }
    CHECK(select_f64(0, 1.5, 2.5) == 2.5, 52);
    CHECK(select_f64(1, 1.5, 2.5) == 1.5, 53);
    CHECK(args8f(1, 2, 3, 4, 5, 6, 7, 8) == 36.0, 54);
    CHECK(mixed(1, 0.5, 2, 1.5, 3, 2.5, 4, 3.5, 5, 4.5, 6, 5.5, 7, 6.5, 8, 7.5) == 68.0, 55);
    uint8_t fbuf[16];
    memset(fbuf, 0, sizeof(fbuf));
    CHECK(float_mem(fbuf, 2.5, 0.5f) == 3.0, 56);
    double saved;
    memcpy(&saved, fbuf, 8);
    float savedf;
    memcpy(&savedf, fbuf + 8, 4);
    CHECK(saved == 2.5 && savedf == 0.5f, 57);
    if (many_args(1, 0.5, 2, 1.5, 3, 2.5, 4, 3.5, 5, 4.5, 6, 5.5, 7, 6.5, 8, 7.5, 9, 8.5, 10, 9.5) != 1555555555.5) return 90;
    struct mixed m = make_mixed(7, 2.5);
    if (m.a != 7 || m.b != 2.5) return 91;
    struct triple three = keep_triple((struct triple){ 1.5f, 2.5f, 3.5f });
    if (three.a != 1.5f || three.b != 2.5f || three.c != 3.5f) return 92;
    struct wide large = keep_wide(9, (struct wide){ 1, 2, 3 });
    if (large.a != 1 || large.b != 2 || large.c != 3) return 93;
    struct pair split = late_pair(1, 2, 3, 4, 5, 6, 7, (struct pair){ 40, 41 }, 8);
    if (split.a != 40 || split.b != 41) return 94;
    struct wide twice = through_structs((struct wide){ 7, 8, 9 }, (struct pair){ 1, 2 });
    if (twice.a != 7 || twice.b != 8 || twice.c != 9) return 95;
    if (call_variadic(1.5, 7, 0.25) != 3 + 150.0 + 70.0 + 0.25) return 96;
    if (add_variadic(10, (int64_t)1, 0.0, (int64_t)1, 1.0, (int64_t)1, 2.0, (int64_t)1, 3.0, (int64_t)1, 4.0, (int64_t)1, 5.0, (int64_t)1, 6.0, (int64_t)1, 7.0, (int64_t)1, 8.0, (int64_t)1, 9.0) != 1234567900LL) return 97;
    if (bump_per_thread() != 106 || bump_per_thread() != 107) return 99;
    if (sum_triples(0, (struct triple){ 1.5f, 0, 0 }, (struct triple){ 2.5f, 0, 0 }, (struct wide){ 8, 0, 0 }) != 12.0f) return 100;
    if (shift_by_zero(0x80000001u) != 0x80000001u) return 101;
    printf("ok\n");
    return 0;
}
