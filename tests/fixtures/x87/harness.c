#include <stdio.h>

typedef long double ld;

void arithmetic(ld, ld, ld *);
ld less(ld, ld);
int unordered(ld, ld);
ld swapping(ld, ld, long);
void from_integers(long, unsigned long, int, ld *);
long to_signed(ld);
unsigned long to_unsigned(ld);
unsigned to_unsigned32(ld);
double narrow(ld);
ld widen(float, double);
ld constant(void);
ld calls_host(ld, ld);
ld variadic(long, ...);

ld host(ld a, long k, ld b) { return a * k - b; }

static int failures;

#define CHECK(condition)                              \
    do {                                              \
        if (!(condition)) {                           \
            printf("line %d: %s\n", __LINE__, #condition); \
            failures++;                               \
        }                                             \
    } while (0)

int main(void) {
    volatile ld third = 1.0L / 3, big = 1e4000L, nan = __builtin_nanl("");
    ld a = third, b = 1.1L, out[6];

    arithmetic(a, b, out);
    CHECK(out[0] == a + b);
    CHECK(out[1] == a - b);
    CHECK(out[2] == a * b);
    CHECK(out[3] == a / b);
    CHECK(out[4] == -a);
    CHECK(out[5] == a);

    CHECK(less(a, b) == a);
    CHECK(less(b, a) == a);
    CHECK(less(nan, b) == b);
    CHECK(unordered(nan, a) == 1);
    CHECK(unordered(a, big) == 0);

    CHECK(swapping(a, b, 0) == a - b);
    CHECK(swapping(a, b, 7) == b - a);
    CHECK(swapping(a, b, 8) == a - b);

    ld integers[4];
    from_integers(-5, 0xfffffffffffffffdUL, -2, integers);
    CHECK(integers[0] == -5);
    CHECK(integers[1] == 18446744073709551613.0L);
    CHECK(integers[2] == -2);
    CHECK(integers[3] == 4294967294.0L);
    from_integers(0, 0x8000000000000001UL, 0, integers);
    CHECK(integers[1] == 9223372036854775809.0L);

    CHECK(to_signed(-2.9L) == -2);
    CHECK(to_signed(-9223372036854775808.0L) == -9223372036854775807L - 1);
    CHECK(to_unsigned(2.9L) == 2);
    CHECK(to_unsigned(9223372036854775808.0L) == 0x8000000000000000UL);
    CHECK(to_unsigned(18446744073709551615.0L) == 0xffffffffffffffffUL);
    CHECK(to_unsigned32(4294967295.5L) == 4294967295U);
    /* The rounding mode that the conversions change has to be restored. */
    CHECK(narrow(0x1.000000000000081p0L) == 0x1.0000000000001p0);
    CHECK(narrow(big) == __builtin_inf());
    CHECK(widen(0.5f, 0.1) == (ld)0.5f + (ld)0.1);
    CHECK(constant() == 1.1L);

    ld first = host(a, 3, b), second = host(first, 3, a);
    CHECK(calls_host(a, b) == first + second);
    CHECK(variadic(3, 2L, a, 3L, b, 4L, big) == 2 * a + 3 * b + 4 * big);

    for (int i = 0; i < 100; i++) {
        CHECK(calls_host(a, b) == first + second);
    }
    return failures != 0;
}
