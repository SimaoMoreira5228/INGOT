#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int64_t pressure_gpr(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
extern double pressure_fpr(double, double, double, double, double, double, double, double);
extern int64_t mem_scaled(uint8_t *p, int64_t i, int64_t v);
extern int64_t alloca_scaled(int64_t i, int64_t v);
extern int64_t globals_add(double y);
extern int32_t globals_store(int32_t v);
extern int64_t rotate4(int64_t n);
extern double mix_fn(int64_t a, double b);
extern double apply_mix(double (*fn)(int64_t, double), int64_t a, double b);
extern int64_t narrow_mix(int32_t a, int32_t b, int64_t c);
extern int64_t shrink_fast(int64_t x);

extern int64_t asm_call_pressure_gpr(int64_t seed, int64_t *out);
extern int64_t asm_call_pressure_fpr(const double *args, int64_t *out);

__asm__(
    ".text\n"
    ".global asm_call_pressure_gpr\n"
    "asm_call_pressure_gpr:\n"
    "  stp x29, x30, [sp, #-16]!\n"
    "  stp x19, x20, [sp, #-16]!\n"
    "  stp x21, x22, [sp, #-16]!\n"
    "  stp x23, x24, [sp, #-16]!\n"
    "  stp x25, x26, [sp, #-16]!\n"
    "  stp x27, x28, [sp, #-16]!\n"
    "  stp d8, d9, [sp, #-16]!\n"
    "  stp d10, d11, [sp, #-16]!\n"
    "  stp d12, d13, [sp, #-16]!\n"
    "  stp d14, d15, [sp, #-16]!\n"
    "  sub sp, sp, #16\n"
    "  str x1, [sp]\n"
    "  mov x9, x0\n"
    "  mov x19, x9\n"
    "  add x20, x9, #1\n"
    "  add x21, x9, #2\n"
    "  add x22, x9, #3\n"
    "  add x23, x9, #4\n"
    "  add x24, x9, #5\n"
    "  add x25, x9, #6\n"
    "  add x26, x9, #7\n"
    "  add x27, x9, #8\n"
    "  add x28, x9, #9\n"
    "  fmov d8, x19\n"
    "  fmov d9, x20\n"
    "  fmov d10, x21\n"
    "  fmov d11, x22\n"
    "  fmov d12, x23\n"
    "  fmov d13, x24\n"
    "  fmov d14, x25\n"
    "  fmov d15, x26\n"
    "  mov x0, x9\n"
    "  add x1, x9, #1\n"
    "  add x2, x9, #2\n"
    "  add x3, x9, #3\n"
    "  add x4, x9, #4\n"
    "  add x5, x9, #5\n"
    "  bl pressure_gpr\n"
    "  ldr x2, [sp]\n"
    "  str x0, [x2]\n"
    "  stp x19, x20, [x2, #8]\n"
    "  stp x21, x22, [x2, #24]\n"
    "  stp x23, x24, [x2, #40]\n"
    "  stp x25, x26, [x2, #56]\n"
    "  stp x27, x28, [x2, #72]\n"
    "  fmov x10, d8\n"
    "  str x10, [x2, #88]\n"
    "  fmov x10, d9\n"
    "  str x10, [x2, #96]\n"
    "  fmov x10, d10\n"
    "  str x10, [x2, #104]\n"
    "  fmov x10, d11\n"
    "  str x10, [x2, #112]\n"
    "  fmov x10, d12\n"
    "  str x10, [x2, #120]\n"
    "  fmov x10, d13\n"
    "  str x10, [x2, #128]\n"
    "  fmov x10, d14\n"
    "  str x10, [x2, #136]\n"
    "  fmov x10, d15\n"
    "  str x10, [x2, #144]\n"
    "  add sp, sp, #16\n"
    "  ldp d14, d15, [sp], #16\n"
    "  ldp d12, d13, [sp], #16\n"
    "  ldp d10, d11, [sp], #16\n"
    "  ldp d8, d9, [sp], #16\n"
    "  ldp x27, x28, [sp], #16\n"
    "  ldp x25, x26, [sp], #16\n"
    "  ldp x23, x24, [sp], #16\n"
    "  ldp x21, x22, [sp], #16\n"
    "  ldp x19, x20, [sp], #16\n"
    "  ldp x29, x30, [sp], #16\n"
    "  mov x0, #0\n"
    "  ret\n"
    ".global asm_call_pressure_fpr\n"
    "asm_call_pressure_fpr:\n"
    "  stp x29, x30, [sp, #-16]!\n"
    "  stp x19, x20, [sp, #-16]!\n"
    "  stp x21, x22, [sp, #-16]!\n"
    "  stp x23, x24, [sp, #-16]!\n"
    "  stp x25, x26, [sp, #-16]!\n"
    "  stp x27, x28, [sp, #-16]!\n"
    "  stp d8, d9, [sp, #-16]!\n"
    "  stp d10, d11, [sp, #-16]!\n"
    "  stp d12, d13, [sp, #-16]!\n"
    "  stp d14, d15, [sp, #-16]!\n"
    "  sub sp, sp, #16\n"
    "  str x1, [sp]\n"
    "  ldr d0, [x0]\n"
    "  ldr d1, [x0, #8]\n"
    "  ldr d2, [x0, #16]\n"
    "  ldr d3, [x0, #24]\n"
    "  ldr d4, [x0, #32]\n"
    "  ldr d5, [x0, #40]\n"
    "  ldr d6, [x0, #48]\n"
    "  ldr d7, [x0, #56]\n"
    "  mov x9, #256\n"
    "  mov x19, x9\n"
    "  add x20, x9, #1\n"
    "  add x21, x9, #2\n"
    "  add x22, x9, #3\n"
    "  add x23, x9, #4\n"
    "  add x24, x9, #5\n"
    "  add x25, x9, #6\n"
    "  add x26, x9, #7\n"
    "  add x27, x9, #8\n"
    "  add x28, x9, #9\n"
    "  fmov d8, x19\n"
    "  fmov d9, x20\n"
    "  fmov d10, x21\n"
    "  fmov d11, x22\n"
    "  fmov d12, x23\n"
    "  fmov d13, x24\n"
    "  fmov d14, x25\n"
    "  fmov d15, x26\n"
    "  bl pressure_fpr\n"
    "  ldr x2, [sp]\n"
    "  str d0, [x2]\n"
    "  stp x19, x20, [x2, #8]\n"
    "  stp x21, x22, [x2, #24]\n"
    "  stp x23, x24, [x2, #40]\n"
    "  stp x25, x26, [x2, #56]\n"
    "  stp x27, x28, [x2, #72]\n"
    "  fmov x10, d8\n"
    "  str x10, [x2, #88]\n"
    "  fmov x10, d9\n"
    "  str x10, [x2, #96]\n"
    "  fmov x10, d10\n"
    "  str x10, [x2, #104]\n"
    "  fmov x10, d11\n"
    "  str x10, [x2, #112]\n"
    "  fmov x10, d12\n"
    "  str x10, [x2, #120]\n"
    "  fmov x10, d13\n"
    "  str x10, [x2, #128]\n"
    "  fmov x10, d14\n"
    "  str x10, [x2, #136]\n"
    "  fmov x10, d15\n"
    "  str x10, [x2, #144]\n"
    "  add sp, sp, #16\n"
    "  ldp d14, d15, [sp], #16\n"
    "  ldp d12, d13, [sp], #16\n"
    "  ldp d10, d11, [sp], #16\n"
    "  ldp d8, d9, [sp], #16\n"
    "  ldp x27, x28, [sp], #16\n"
    "  ldp x25, x26, [sp], #16\n"
    "  ldp x23, x24, [sp], #16\n"
    "  ldp x21, x22, [sp], #16\n"
    "  ldp x19, x20, [sp], #16\n"
    "  ldp x29, x30, [sp], #16\n"
    "  mov x0, #0\n"
    "  ret\n"
);

static int64_t ref_pressure_gpr(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f) {
    uint64_t t0 = (uint64_t)a * 3u;
    uint64_t t1 = (uint64_t)b * 5u;
    uint64_t t2 = (uint64_t)c * 7u;
    uint64_t t3 = (uint64_t)d * 11u;
    uint64_t t4 = (uint64_t)e * 13u;
    uint64_t t5 = (uint64_t)f * 17u;
    uint64_t t6 = t0 ^ t1;
    uint64_t t7 = t2 - t3;
    uint64_t t8 = t4 + t5;
    uint64_t t9 = t6 + t7;
    uint64_t t10 = t9 + t8;
    uint64_t r = t10 + 1u;
    uint64_t sum = r + t0 + t1 + t2 + t3 + t4 + t5 + t6 + t7 + t8;
    sum += (uint64_t)a + (uint64_t)b + (uint64_t)c + (uint64_t)d + (uint64_t)e + (uint64_t)f;
    return (int64_t)sum;
}

static double ref_pressure_fpr(double a, double b, double c, double d, double e, double f, double g, double h) {
    double s0 = a * b;
    double s1 = c * d;
    double s2 = e * f;
    double s3 = g * h;
    double t0 = s0 - s1;
    double t1 = s2 + s3;
    double t2 = t0 * 2.0;
    double t3 = t1 * 0.5;
    double t4 = t2 + t3;
    double r = t4 + 1.0;
    return r + s0 + s1 + s2 + s3 + t0 + t1 + t2 + t3 + a + b + c + d + e + f + g + h;
}

static double c_mix(int64_t a, double b) {
    return (double)a * 0.5 + b;
}

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

int main(void) {
    int64_t out[19];
    int64_t seeds[3] = {5, -17, 123456};
    for (int s = 0; s < 3; s++) {
        int64_t seed = seeds[s];
        CHECK(asm_call_pressure_gpr(seed, out) == 0, 1);
        CHECK(out[0] == ref_pressure_gpr(seed, seed + 1, seed + 2, seed + 3, seed + 4, seed + 5), 2);
        for (int i = 0; i < 10; i++) {
            CHECK(out[1 + i] == seed + i, 3);
        }
        for (int i = 0; i < 8; i++) {
            CHECK(out[11 + i] == seed + i, 4);
        }
        CHECK(pressure_gpr(7 + s, -3, 11, 19, -23, 29) == ref_pressure_gpr(7 + s, -3, 11, 19, -23, 29), 5);
    }

    double args[8] = {1.5, -2.25, 0.75, 3.5, -1.0, 2.0, 4.25, -0.5};
    int64_t out_f[19];
    CHECK(asm_call_pressure_fpr(args, out_f) == 0, 6);
    double got_f;
    memcpy(&got_f, &out_f[0], sizeof(got_f));
    CHECK(fabs(got_f - ref_pressure_fpr(args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7])) < 1e-9, 7);
    for (int i = 0; i < 10; i++) {
        CHECK(out_f[1 + i] == 256 + i, 8);
    }
    for (int i = 0; i < 8; i++) {
        CHECK(out_f[11 + i] == 256 + i, 9);
    }
    double direct_f = pressure_fpr(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0);
    CHECK(fabs(direct_f - ref_pressure_fpr(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0)) < 1e-9, 10);

    int64_t words[16];
    memset(words, 0, sizeof(words));
    CHECK(mem_scaled((uint8_t *)words, 5, 0x1122334455667788LL) == 0x1122334455667788LL, 11);
    CHECK(words[5] == 0x1122334455667788LL, 12);
    CHECK(words[4] == 0 && words[6] == 0, 13);
    CHECK(alloca_scaled(0, 111) == 111, 14);
    CHECK(alloca_scaled(7, 222) == 222, 15);
    CHECK(alloca_scaled(63, -333) == -333, 16);
    for (int i = 0; i <= 9; i++) {
        CHECK(rotate4(i) == 1 + (i % 4), 17);
    }

    int64_t global0 = (int64_t)-3 + 1000 + (int64_t)-70000 + 4886718345LL + 3;
    CHECK(globals_add(3.75) == global0, 18);
    CHECK(globals_store(-12345) == -12345, 19);
    int64_t global1 = (int64_t)-3 + 1000 + (int64_t)-12345 + 4886718345LL + 9;
    CHECK(globals_add(3.75) == global1, 20);

    CHECK(fabs(apply_mix(c_mix, 7, 1.25) - 4.75) < 1e-9, 21);
    CHECK(fabs(apply_mix(mix_fn, 4, 2.5) - 10.25) < 1e-9, 22);
    CHECK(fabs(mix_fn(-6, 3.0) - (-17.75)) < 1e-9, 23);

    int32_t vals[4][2] = {{-5, 7}, {200, -100}, {1000, 0x12345}, {0x7F, -0x80}};
    for (int i = 0; i < 4; i++) {
        for (int c = 0; c < 2; c++) {
            int8_t ta = (int8_t)vals[i][0];
            int8_t tb8 = (int8_t)vals[i][1];
            uint16_t tb16 = (uint16_t)vals[i][1];
            int64_t se = (int64_t)ta;
            uint64_t ze = (uint64_t)tb16;
            uint64_t sel = c ? (uint64_t)se : ze;
            uint64_t exp = sel + (ta < tb8 ? 1u : 0u);
            CHECK(narrow_mix(vals[i][0], vals[i][1], c) == (int64_t)exp, 24);
        }
    }
    CHECK(shrink_fast(0) == 42, 25);
    CHECK(shrink_fast(9) == 10, 26);
    printf("ok\n");
    return 0;
}
