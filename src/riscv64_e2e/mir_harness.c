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
    "  addi sp, sp, -112\n"
    "  sd ra, 0(sp)\n"
    "  sd s1, 8(sp)\n"
    "  sd s2, 16(sp)\n"
    "  sd s3, 24(sp)\n"
    "  sd s4, 32(sp)\n"
    "  sd s5, 40(sp)\n"
    "  sd s6, 48(sp)\n"
    "  sd s7, 56(sp)\n"
    "  sd s8, 64(sp)\n"
    "  sd s9, 72(sp)\n"
    "  sd s10, 80(sp)\n"
    "  sd s11, 88(sp)\n"
    "  sd a1, 96(sp)\n"
    "  mv t0, a0\n"
    "  addi s1, t0, 0\n"
    "  addi s2, t0, 1\n"
    "  addi s3, t0, 2\n"
    "  addi s4, t0, 3\n"
    "  addi s5, t0, 4\n"
    "  addi s6, t0, 5\n"
    "  addi s7, t0, 6\n"
    "  addi s8, t0, 7\n"
    "  addi s9, t0, 8\n"
    "  addi s10, t0, 9\n"
    "  addi s11, t0, 10\n"
    "  addi a0, t0, 0\n"
    "  addi a1, t0, 1\n"
    "  addi a2, t0, 2\n"
    "  addi a3, t0, 3\n"
    "  addi a4, t0, 4\n"
    "  addi a5, t0, 5\n"
    "  call pressure_gpr\n"
    "  ld t1, 96(sp)\n"
    "  sd a0, 0(t1)\n"
    "  sd s1, 8(t1)\n"
    "  sd s2, 16(t1)\n"
    "  sd s3, 24(t1)\n"
    "  sd s4, 32(t1)\n"
    "  sd s5, 40(t1)\n"
    "  sd s6, 48(t1)\n"
    "  sd s7, 56(t1)\n"
    "  sd s8, 64(t1)\n"
    "  sd s9, 72(t1)\n"
    "  sd s10, 80(t1)\n"
    "  sd s11, 88(t1)\n"
    "  li a0, 0\n"
    "  ld s1, 8(sp)\n"
    "  ld s2, 16(sp)\n"
    "  ld s3, 24(sp)\n"
    "  ld s4, 32(sp)\n"
    "  ld s5, 40(sp)\n"
    "  ld s6, 48(sp)\n"
    "  ld s7, 56(sp)\n"
    "  ld s8, 64(sp)\n"
    "  ld s9, 72(sp)\n"
    "  ld s10, 80(sp)\n"
    "  ld s11, 88(sp)\n"
    "  ld ra, 0(sp)\n"
    "  addi sp, sp, 112\n"
    "  ret\n"
    ".global asm_call_pressure_fpr\n"
    "asm_call_pressure_fpr:\n"
    "  addi sp, sp, -208\n"
    "  sd ra, 0(sp)\n"
    "  sd s1, 8(sp)\n"
    "  sd s2, 16(sp)\n"
    "  sd s3, 24(sp)\n"
    "  sd s4, 32(sp)\n"
    "  sd s5, 40(sp)\n"
    "  sd s6, 48(sp)\n"
    "  sd s7, 56(sp)\n"
    "  sd s8, 64(sp)\n"
    "  sd s9, 72(sp)\n"
    "  sd s10, 80(sp)\n"
    "  sd s11, 88(sp)\n"
    "  fsd fs0, 96(sp)\n"
    "  fsd fs1, 104(sp)\n"
    "  fsd fs2, 112(sp)\n"
    "  fsd fs3, 120(sp)\n"
    "  fsd fs4, 128(sp)\n"
    "  fsd fs5, 136(sp)\n"
    "  fsd fs6, 144(sp)\n"
    "  fsd fs7, 152(sp)\n"
    "  fsd fs8, 160(sp)\n"
    "  fsd fs9, 168(sp)\n"
    "  fsd fs10, 176(sp)\n"
    "  fsd fs11, 184(sp)\n"
    "  sd a0, 192(sp)\n"
    "  sd a1, 200(sp)\n"
    "  fld fa0, 0(a0)\n"
    "  fld fa1, 8(a0)\n"
    "  fld fa2, 16(a0)\n"
    "  fld fa3, 24(a0)\n"
    "  fld fa4, 32(a0)\n"
    "  fld fa5, 40(a0)\n"
    "  fld fa6, 48(a0)\n"
    "  fld fa7, 56(a0)\n"
    "  li t1, 256\n"
    "  addi s1, t1, 0\n"
    "  addi s2, t1, 1\n"
    "  addi s3, t1, 2\n"
    "  addi s4, t1, 3\n"
    "  addi s5, t1, 4\n"
    "  addi s6, t1, 5\n"
    "  addi s7, t1, 6\n"
    "  addi s8, t1, 7\n"
    "  addi s9, t1, 8\n"
    "  addi s10, t1, 9\n"
    "  addi s11, t1, 10\n"
    "  li t1, 512\n"
    "  addi t0, t1, 0\n"
    "  fmv.d.x fs0, t0\n"
    "  addi t0, t1, 1\n"
    "  fmv.d.x fs1, t0\n"
    "  addi t0, t1, 2\n"
    "  fmv.d.x fs2, t0\n"
    "  addi t0, t1, 3\n"
    "  fmv.d.x fs3, t0\n"
    "  addi t0, t1, 4\n"
    "  fmv.d.x fs4, t0\n"
    "  addi t0, t1, 5\n"
    "  fmv.d.x fs5, t0\n"
    "  addi t0, t1, 6\n"
    "  fmv.d.x fs6, t0\n"
    "  addi t0, t1, 7\n"
    "  fmv.d.x fs7, t0\n"
    "  addi t0, t1, 8\n"
    "  fmv.d.x fs8, t0\n"
    "  addi t0, t1, 9\n"
    "  fmv.d.x fs9, t0\n"
    "  addi t0, t1, 10\n"
    "  fmv.d.x fs10, t0\n"
    "  addi t0, t1, 11\n"
    "  fmv.d.x fs11, t0\n"
    "  call pressure_fpr\n"
    "  ld t2, 200(sp)\n"
    "  fmv.x.d t3, fa0\n"
    "  sd t3, 0(t2)\n"
    "  sd s1, 8(t2)\n"
    "  sd s2, 16(t2)\n"
    "  sd s3, 24(t2)\n"
    "  sd s4, 32(t2)\n"
    "  sd s5, 40(t2)\n"
    "  sd s6, 48(t2)\n"
    "  sd s7, 56(t2)\n"
    "  sd s8, 64(t2)\n"
    "  sd s9, 72(t2)\n"
    "  sd s10, 80(t2)\n"
    "  sd s11, 88(t2)\n"
    "  fmv.x.d t3, fs0\n"
    "  sd t3, 96(t2)\n"
    "  fmv.x.d t3, fs1\n"
    "  sd t3, 104(t2)\n"
    "  fmv.x.d t3, fs2\n"
    "  sd t3, 112(t2)\n"
    "  fmv.x.d t3, fs3\n"
    "  sd t3, 120(t2)\n"
    "  fmv.x.d t3, fs4\n"
    "  sd t3, 128(t2)\n"
    "  fmv.x.d t3, fs5\n"
    "  sd t3, 136(t2)\n"
    "  fmv.x.d t3, fs6\n"
    "  sd t3, 144(t2)\n"
    "  fmv.x.d t3, fs7\n"
    "  sd t3, 152(t2)\n"
    "  fmv.x.d t3, fs8\n"
    "  sd t3, 160(t2)\n"
    "  fmv.x.d t3, fs9\n"
    "  sd t3, 168(t2)\n"
    "  fmv.x.d t3, fs10\n"
    "  sd t3, 176(t2)\n"
    "  fmv.x.d t3, fs11\n"
    "  sd t3, 184(t2)\n"
    "  li a0, 0\n"
    "  fld fs0, 96(sp)\n"
    "  fld fs1, 104(sp)\n"
    "  fld fs2, 112(sp)\n"
    "  fld fs3, 120(sp)\n"
    "  fld fs4, 128(sp)\n"
    "  fld fs5, 136(sp)\n"
    "  fld fs6, 144(sp)\n"
    "  fld fs7, 152(sp)\n"
    "  fld fs8, 160(sp)\n"
    "  fld fs9, 168(sp)\n"
    "  fld fs10, 176(sp)\n"
    "  fld fs11, 184(sp)\n"
    "  ld s1, 8(sp)\n"
    "  ld s2, 16(sp)\n"
    "  ld s3, 24(sp)\n"
    "  ld s4, 32(sp)\n"
    "  ld s5, 40(sp)\n"
    "  ld s6, 48(sp)\n"
    "  ld s7, 56(sp)\n"
    "  ld s8, 64(sp)\n"
    "  ld s9, 72(sp)\n"
    "  ld s10, 80(sp)\n"
    "  ld s11, 88(sp)\n"
    "  ld ra, 0(sp)\n"
    "  addi sp, sp, 208\n"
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
    int64_t out[12];
    int64_t seeds[3] = {5, -17, 123456};
    for (int s = 0; s < 3; s++) {
        int64_t seed = seeds[s];
        CHECK(asm_call_pressure_gpr(seed, out) == 0, 1);
        CHECK(out[0] == ref_pressure_gpr(seed, seed + 1, seed + 2, seed + 3, seed + 4, seed + 5), 2);
        for (int i = 0; i < 11; i++) {
            CHECK(out[1 + i] == seed + i, 3);
        }
        CHECK(pressure_gpr(7 + s, -3, 11, 19, -23, 29) == ref_pressure_gpr(7 + s, -3, 11, 19, -23, 29), 5);
    }

    double args[8] = {1.5, -2.25, 0.75, 3.5, -1.0, 2.0, 4.25, -0.5};
    int64_t out_f[24];
    CHECK(asm_call_pressure_fpr(args, out_f) == 0, 6);
    double got_f;
    memcpy(&got_f, &out_f[0], sizeof(got_f));
    CHECK(fabs(got_f - ref_pressure_fpr(args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7])) < 1e-9, 7);
    for (int i = 0; i < 11; i++) {
        CHECK(out_f[1 + i] == 256 + i, 8);
    }
    for (int i = 0; i < 12; i++) {
        CHECK(out_f[12 + i] == 512 + i, 9);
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
