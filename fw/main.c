/*
 * MVU firmware test. One binary for Renode, the Verilator SoC and (later) the board.
 * Output must be byte-identical on every target: print results, never timing.
 */
#include <stdint.h>

#include "platform.h"
#include "vectors.h"

#define POLL_LIMIT 200000u
#define SENTINEL   0x5A5A5A5Au

static int8_t mat_buf[64] __attribute__((aligned(4)));
static int8_t vec_buf[16] __attribute__((aligned(4)));
static int32_t dst_buf[12] __attribute__((aligned(4)));

static void putc_(char c) { UART_DATA = (uint8_t)c; }

static void puts_(const char *s)
{
    while (*s) {
        putc_(*s++);
    }
}

static void put_hex(uint32_t v)
{
    static const char digits[] = "0123456789abcdef";
    puts_("0x");
    for (int shift = 28; shift >= 0; shift -= 4) {
        putc_(digits[(v >> shift) & 0xFu]);
    }
}

static void put_dec2(unsigned v)
{
    putc_((char)('0' + (v / 10u) % 10u));
    putc_((char)('0' + v % 10u));
}

static uint32_t checksum(const int32_t *y, unsigned n)
{
    uint32_t acc = 0;
    for (unsigned i = 0; i < n; i++) {
        acc = (acc << 5) | (acc >> 27);
        acc ^= (uint32_t)y[i];
    }
    return acc;
}

/* Start the MVU and poll until DONE. Returns STATUS, or 0 on timeout. */
static uint32_t mvu_run(uint32_t mat, uint32_t vec, uint32_t dst, unsigned rows, unsigned cols)
{
    MVU_MAT_ADDR = mat;
    MVU_VEC_ADDR = vec;
    MVU_DST_ADDR = dst;
    MVU_DIM = MVU_DIM_VAL(rows, cols);
    MVU_CTRL = MVU_CTRL_START;
    for (uint32_t i = 0; i < POLL_LIMIT; i++) {
        uint32_t st = MVU_STATUS;
        if (st & MVU_STATUS_DONE) {
            return st;
        }
    }
    return 0;
}

static void clear_dst(void)
{
    for (unsigned i = 0; i < 12; i++) {
        dst_buf[i] = (int32_t)SENTINEL;
    }
}

static int run_case(unsigned idx, const mvu_case_t *c)
{
    for (unsigned i = 0; i < 64; i++) {
        mat_buf[i] = c->mat[i / 8][i % 8];
    }
    for (unsigned i = 0; i < 8; i++) {
        vec_buf[i] = c->vec[i];
    }
    clear_dst();
    uint32_t st = mvu_run((uint32_t)mat_buf, (uint32_t)vec_buf, (uint32_t)dst_buf, c->rows, c->cols);

    int ok = (st & (MVU_STATUS_DONE | MVU_STATUS_ERR | MVU_STATUS_BUSY)) == MVU_STATUS_DONE;
    for (unsigned r = 0; r < 12; r++) {
        int32_t want = r < c->rows ? c->expected[r] : (int32_t)SENTINEL;
        ok &= dst_buf[r] == want;
    }
    uint32_t sum = checksum(dst_buf, c->rows);
    ok &= sum == c->checksum;

    puts_("case ");
    put_dec2(idx);
    putc_(' ');
    putc_((char)('0' + c->rows));
    putc_('x');
    putc_((char)('0' + c->cols));
    puts_(ok ? " ok " : " FAIL ");
    put_hex(sum);
    putc_('\n');
    return ok;
}

static int run_err_case(unsigned idx, const mvu_err_case_t *e)
{
    clear_dst();
    uint32_t st = mvu_run((uint32_t)mat_buf + e->mat_off, (uint32_t)vec_buf + e->vec_off,
                          (uint32_t)dst_buf + e->dst_off, e->rows, e->cols);
    int ok = st == (MVU_STATUS_DONE | MVU_STATUS_ERR);
    for (unsigned r = 0; r < 12; r++) {
        ok &= dst_buf[r] == (int32_t)SENTINEL;
    }
    puts_("err  ");
    put_dec2(idx);
    puts_(ok ? " ok\n" : " FAIL\n");
    return ok;
}

int main(void)
{
    UART_CLKDIV = 4; /* fast UART for simulation; Renode ignores it */
    puts_("vp-same-firmware: MVU test\n");

    unsigned pass = 0;
    unsigned total = 0;

    uint32_t id = MVU_ID;
    puts_("mvu id ");
    put_hex(id);
    putc_('\n');
    pass += id == MVU_ID_V1;
    total++;

    for (unsigned i = 0; i < MVU_N_CASES; i++) {
        pass += run_case(i, &mvu_cases[i]);
        total++;
    }
    for (unsigned i = 0; i < MVU_N_ERR_CASES; i++) {
        pass += run_err_case(i, &mvu_err_cases[i]);
        total++;
    }

    puts_(pass == total ? "RESULT: PASS " : "RESULT: FAIL ");
    put_dec2(pass);
    putc_('/');
    put_dec2(total);
    putc_('\n');
    return pass == total ? 0 : 1;
}
