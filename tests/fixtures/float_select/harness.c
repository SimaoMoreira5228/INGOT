#include <stdio.h>
#include <string.h>

#define SELECTS(T, S, P, E)                                  \
    T S##_##P##_ab(T, T, T, T);                              \
    T S##_##P##_ba(T, T, T, T);                              \
    T S##_##P##_cd(T, T, T, T);                              \
    T S##_##P##_br(T, T, T, T);                              \
    T S##_##P##_zero(T, T, T, T);                            \
    static void check_##S##_##P(T a, T b, T c, T d) {        \
        int holds = E(a, b);                                 \
        expect_##S(#S "_" #P "_ab", S##_##P##_ab(a, b, c, d), holds ? a : b); \
        expect_##S(#S "_" #P "_ba", S##_##P##_ba(a, b, c, d), holds ? b : a); \
        expect_##S(#S "_" #P "_cd", S##_##P##_cd(a, b, c, d), holds ? c : d); \
        expect_##S(#S "_" #P "_br", S##_##P##_br(a, b, c, d), holds ? c : d); \
        expect_##S(#S "_" #P "_zero", S##_##P##_zero(a, b, c, d), E(a, (T)0) ? c : d); \
    }

#define OLT(a, b) ((a) < (b))
#define OLE(a, b) ((a) <= (b))
#define OGT(a, b) ((a) > (b))
#define OGE(a, b) ((a) >= (b))
#define OEQ(a, b) ((a) == (b))
#define NE(a, b) ((a) != (b))
#define ONE(a, b) __builtin_islessgreater(a, b)
#define ORD(a, b) (!__builtin_isunordered(a, b))
#define UNO(a, b) __builtin_isunordered(a, b)

static int failures;

static void expect_bits(const char *name, const void *got, const void *want, size_t size) {
    if (memcmp(got, want, size) != 0 && failures++ < 10) {
        printf("%s differs\n", name);
    }
}

static void expect_f32(const char *name, float got, float want) {
    expect_bits(name, &got, &want, sizeof got);
}

static void expect_f64(const char *name, double got, double want) {
    expect_bits(name, &got, &want, sizeof got);
}

#define ALL(T, S)            \
    SELECTS(T, S, olt, OLT)  \
    SELECTS(T, S, ole, OLE)  \
    SELECTS(T, S, ogt, OGT)  \
    SELECTS(T, S, oge, OGE)  \
    SELECTS(T, S, oeq, OEQ)  \
    SELECTS(T, S, ne, NE)    \
    SELECTS(T, S, one, ONE)  \
    SELECTS(T, S, ord, ORD)  \
    SELECTS(T, S, uno, UNO)  \
    T S##_neg(T, T, T, T);   \
    T S##_abs(T, T, T, T);   \
    T S##_poly(T, T, T, T);

ALL(float, f32)
ALL(double, f64)

#define RUN(T, S, FABS)                                                             \
    do {                                                                            \
        const T values[] = {0, -(T)0, 1.5, -1.5, 3, __builtin_inf(), -__builtin_inf(), __builtin_nan("")}; \
        for (int i = 0; i < 8; i++) {                                               \
            for (int j = 0; j < 8; j++) {                                           \
                T a = values[i], b = values[j];                                     \
                T c = values[(i + 1) % 8], d = values[(j + 3) % 8];                 \
                check_##S##_olt(a, b, c, d);                                        \
                check_##S##_ole(a, b, c, d);                                        \
                check_##S##_ogt(a, b, c, d);                                        \
                check_##S##_oge(a, b, c, d);                                        \
                check_##S##_oeq(a, b, c, d);                                        \
                check_##S##_ne(a, b, c, d);                                         \
                check_##S##_one(a, b, c, d);                                        \
                check_##S##_ord(a, b, c, d);                                        \
                check_##S##_uno(a, b, c, d);                                        \
                expect_##S(#S "_neg", S##_neg(a, b, c, d), -a);                     \
                expect_##S(#S "_abs", S##_abs(a, b, c, d), FABS(a));                \
                if (a == a) {                                                       \
                    T three = 3;                                                    \
                    expect_##S(#S "_poly", S##_poly(a, b, c, d), (T)0 + (three - (2 * a - three) / three)); \
                }                                                                   \
            }                                                                       \
        }                                                                           \
    } while (0)

int main(void) {
    RUN(float, f32, __builtin_fabsf);
    RUN(double, f64, __builtin_fabs);
    return failures != 0;
}
