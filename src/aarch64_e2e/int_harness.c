#include <stdio.h>
#include <stdint.h>
#include <string.h>

extern int64_t i64ops(int64_t a, int64_t b);
extern int32_t udiv_i32(uint32_t a, uint32_t b);
extern int32_t sdiv_i32(int32_t a, int32_t b);
extern uint8_t ops_i8(uint8_t a, uint8_t b);
extern int8_t sdiv_i8(int8_t a, int8_t b);
extern uint16_t ops_i16(uint16_t a, uint16_t b);
extern int16_t shift_i16(int16_t a, int16_t b);
extern int64_t shift_i64(int64_t a, int64_t b);
extern int64_t cast_round(int64_t a);
extern int64_t signed_cmp_i8(int8_t a, int8_t b);
extern int64_t unsigned_cmp_i32(uint32_t a, uint32_t b);
extern int64_t sdiv_safe_i64(int64_t a, int64_t b);
extern int64_t urem_safe_i64(uint64_t a, uint64_t b);
extern int16_t sdiv_i16(int16_t a, int16_t b);
extern int64_t i1_slt(int64_t a, int64_t b);
extern int64_t i1_add(int64_t a, int64_t b);
extern int64_t i1_sdiv_safe(int64_t a, int64_t b);
extern int64_t icmp_mask_i64(int64_t a, int64_t b);
extern int64_t const_neg(void);
extern int64_t swap_loop(int64_t n);
extern int64_t rec(int64_t n);
extern int64_t inc_global(int64_t x);
extern int64_t get_global(void);
extern void set_void(int64_t x);
extern int32_t globals32(int32_t x);
extern int64_t alloca_sum(void);
extern int64_t fill_buf(uint8_t *buf);
extern int64_t load_off(uint8_t *p, int64_t off);
extern int64_t args8i(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
extern int64_t apply(int64_t (*fn)(int64_t), int64_t x);
extern int64_t large_frame(int64_t x);
extern int64_t select_test(int64_t c, int64_t a, int64_t b);
extern int64_t freeze_i64(int64_t x);
extern int64_t check_ok(uint8_t *p, int64_t i, int64_t n);

static int64_t times3(int64_t x) {
    return x * 3;
}

#define CHECK(cond, code) do { if (!(cond)) { printf("FAIL %d: %s\n", (code), #cond); return (code); } } while (0)

int main(void) {
    CHECK(i64ops(37, 5) == 39, 1);
    CHECK(i64ops(-37, 5) == (int64_t)((uint64_t)(-37) + ((uint64_t)(-37) % 5)), 2);
    CHECK((uint32_t)udiv_i32(100, 7) == 16, 3);
    CHECK((uint32_t)udiv_i32(0xFFFFFFFFu, 10) == ((0xFFFFFFFFu / 10) + (0xFFFFFFFFu % 10)), 4);
    CHECK(sdiv_i32(-100, 7) == -12, 5);
    CHECK(sdiv_i32(100, -7) == -16, 6);
    {
        uint8_t a = 200;
        uint8_t b = 90;
        uint8_t c = (uint8_t)(a + b);
        c = (uint8_t)(c * b);
        c ^= a;
        c = (uint8_t)(c - b);
        CHECK(ops_i8(a, b) == c, 7);
    }
    CHECK(sdiv_i8(-100, 7) == -16, 8);
    {
        uint16_t a = 60000;
        uint16_t b = 300;
        uint16_t x = (uint16_t)(a - b);
        uint16_t y = (uint16_t)(x * b);
        uint16_t z = (uint16_t)(y | a);
        CHECK(ops_i16(a, b) == z, 9);
    }
    {
        int16_t a = -1234;
        int b = 2;
        uint16_t s = (uint16_t)((uint16_t)a << b);
        uint16_t l = (uint16_t)(s >> 2);
        int16_t r = (int16_t)((int16_t)l >> b);
        CHECK(shift_i16(a, b) == r, 10);
    }
    {
        int64_t a = -1000;
        int64_t b = 4;
        uint64_t s = (uint64_t)a << b;
        uint64_t l = s >> 1;
        int64_t r = (int64_t)l >> b;
        CHECK(shift_i64(a, b) == r, 11);
    }
    CHECK(cast_round(0x1234) == 0, 12);
    CHECK(cast_round(0xFFFF) == 65536, 13);
    CHECK(signed_cmp_i8(-1, 1) == 1, 14);
    CHECK(signed_cmp_i8(1, -1) == 2, 15);
    CHECK(signed_cmp_i8(5, 5) == 0, 16);
    CHECK(unsigned_cmp_i32(5, 5) == 6, 17);
    CHECK(unsigned_cmp_i32(3, 5) == 5, 18);
    CHECK(unsigned_cmp_i32(5, 3) == 0, 19);
    CHECK(sdiv_safe_i64(17, 5) == 5, 20);
    CHECK(sdiv_safe_i64(17, 0) == 0, 21);
    CHECK(sdiv_safe_i64(INT64_MIN, -1) == 0, 22);
    CHECK(sdiv_safe_i64(INT64_MIN, 2) == (INT64_MIN / 2), 23);
    CHECK(urem_safe_i64(18, 5) == 3, 24);
    CHECK(urem_safe_i64(18, 0) == 0, 25);
    CHECK(urem_safe_i64(UINT64_MAX, 10) == (UINT64_MAX % 10), 26);
    {
        int16_t a = -30000;
        int16_t b = 7;
        int16_t q = (int16_t)(a / b);
        int16_t r = (int16_t)(a % b);
        int16_t exp = (int16_t)(q + r);
        CHECK(sdiv_i16(a, b) == exp, 27);
    }
    CHECK(i1_slt(1, 0) == 1, 28);
    CHECK(i1_slt(0, 1) == 0, 29);
    CHECK(i1_slt(1, 1) == 0, 30);
    CHECK(i1_add(1, 1) == 0, 31);
    CHECK(i1_add(1, 0) == 1, 32);
    CHECK(i1_sdiv_safe(1, 1) == 0, 33);
    CHECK(i1_sdiv_safe(1, 0) == 0, 34);
    {
        int64_t vals[5][2] = {
            {1, 2},
            {2, 1},
            {5, 5},
            {(int64_t)0xFFFFFFFFFFFFFFFFULL, 1},
            {1, (int64_t)0xFFFFFFFFFFFFFFFFULL},
        };
        for (int i = 0; i < 5; i++) {
            int64_t a = vals[i][0];
            int64_t b = vals[i][1];
            uint64_t ua = (uint64_t)a;
            uint64_t ub = (uint64_t)b;
            int64_t exp = (a == b)
                | ((a != b) << 1)
                | ((ua < ub) << 2)
                | ((ua <= ub) << 3)
                | ((ua > ub) << 4)
                | ((ua >= ub) << 5)
                | ((a < b) << 6)
                | ((a <= b) << 7)
                | ((a > b) << 8)
                | ((a >= b) << 9);
            if (icmp_mask_i64(a, b) != exp) return 35 + i;
        }
    }
    {
        int64_t a = -5;
        uint64_t b = 0x7FFF0000FFFF0000ULL;
        int64_t exp = (int64_t)((uint64_t)a ^ b);
        CHECK(const_neg() == exp, 40);
    }
    for (int n = 1; n <= 10; n++) {
        CHECK(swap_loop(n) == (n % 2 == 0 ? 2 : 1), 41);
    }
    CHECK(rec(5) == 120, 42);
    CHECK(rec(0) == 1, 43);
    CHECK(get_global() == 7, 44);
    CHECK(inc_global(5) == 12, 45);
    CHECK(get_global() == 12, 46);
    set_void(99);
    CHECK(get_global() == 99, 47);
    CHECK(inc_global(1) == 100, 48);
    CHECK(globals32(5) == 15, 49);
    CHECK(globals32(-15) == 0, 50);
    CHECK(alloca_sum() == 66, 51);
    uint8_t buf[16];
    memset(buf, 0, sizeof(buf));
    int64_t xr = (int64_t)(0xABu ^ 0xBEEFu ^ 0x89ABCDEFu) ^ (int64_t)0x0123456789ABCDEFLL;
    CHECK(fill_buf(buf) == xr, 52);
    CHECK(buf[0] == 0xAB && buf[1] == 0, 53);
    CHECK(buf[2] == 0xEF && buf[3] == 0xBE, 54);
    CHECK(buf[4] == 0xEF && buf[5] == 0xCD && buf[6] == 0xAB && buf[7] == 0x89, 55);
    CHECK(buf[8] == 0xEF && buf[15] == 0x01, 56);
    {
        uint8_t words[3][8];
        memset(words, 0, sizeof(words));
        words[1][0] = 0x78;
        words[1][1] = 0x56;
        words[2][0] = 0x34;
        words[2][1] = 0x12;
        CHECK(load_off(&words[2][0], -8) == 0x5678, 57);
        CHECK(load_off(&words[0][0], 16) == 0x1234, 58);
    }
    CHECK(args8i(1, 2, 3, 4, 5, 6, 7, 8) == 36, 59);
    CHECK(apply(times3, 14) == 42, 60);
    CHECK(large_frame(200) == 400, 61);
    CHECK(large_frame(-1) == 254, 62);
    CHECK(select_test(0, 11, 22) == 22, 63);
    CHECK(select_test(1, 11, 22) == 11, 64);
    CHECK(freeze_i64(-17) == -17, 66);
    {
        uint8_t cbuf[8] = {10, 11, 12, 13, 14, 15, 16, 17};
        CHECK(check_ok(cbuf, 2, 5) == 12, 65);
    }
    printf("ok\n");
    return 0;
}
