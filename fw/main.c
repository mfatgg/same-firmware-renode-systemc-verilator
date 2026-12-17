/*
 * MVU v2 firmware test. One binary for Renode (SystemC model or verilated RTL) and
 * the Verilator SoC. Output must be byte-identical on every target: print results and
 * invariants, never timing or anything a faster or slower model could change.
 *
 * Variants of the interrupt wait (RTL SoC only): -DSLEEP_WAIT sleeps with waitirq
 * and must print the same log; -DRACY_WAIT loses the wakeup and must hang (caught by
 * the SoC bench's watchdog). See wait_irq().
 */
#include <stdint.h>

#include "platform.h"
#include "vectors.h"

#define POLL_LIMIT 2000000u
#define SENTINEL   0x5A5A5A5Au

/* DMA area layout (see fw/link.ld): */
#define D_DESC   (DMA_AREA + 0x0000u)   /* up to 16 descriptors, 32 bytes apart */
#define D_MAT    (DMA_AREA + 0x0400u)   /* 64 bytes per job */
#define D_VEC    (DMA_AREA + 0x0800u)   /* 8 bytes per job */
#define D_DST    (DMA_AREA + 0x0900u)   /* 32 bytes per job */
#define D_ONE    (DMA_AREA + 0x0C00u)   /* single-job tests: descriptor */
#define D_ONE_V  (DMA_AREA + 0x0C40u)
#define D_ONE_Y  (DMA_AREA + 0x0C80u)
#define D_CROSS  (DMA_AREA + 0x1FF8u)   /* matrix crossing the 4 KB boundary at 0xA000 */

static volatile uint32_t g_irq_count;
static volatile uint32_t g_irq_status;
static unsigned g_pass, g_total;

/* ---- console ------------------------------------------------------------------------ */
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

static void put_dec(unsigned v)
{
    char buf[10];
    int n = 0;
    do {
        buf[n++] = (char)('0' + v % 10u);
        v /= 10u;
    } while (v != 0u);
    while (n > 0) {
        putc_(buf[--n]);
    }
}

static void put_dec2(unsigned v)
{
    putc_((char)('0' + (v / 10u) % 10u));
    putc_((char)('0' + v % 10u));
}

static void result(int ok)
{
    g_total++;
    g_pass += ok != 0;
    puts_(ok ? " ok\n" : " FAIL\n");
}

/* ---- interrupt handler (called from crt0.S) -------------------------------------------
 * The MVU line is level-sensitive: the handler must clear the cause (W1C) before it
 * returns, or the CPU re-enters at once. The line can also drop later than the W1C
 * write (here: Renode re-pends the IRQ at retirq before the co-simulation's "line low"
 * arrives), so an entry may find no cause: that one is spurious and only counted
 * apart, never treated as an event. */
static volatile uint32_t g_irq_spurious;

void irq_handler(void);
void irq_handler(void)
{
    uint32_t st = MVU_STATUS & MVU_ST_ENDS;
    if (st == 0u) {
        g_irq_spurious++;
        return;
    }
    g_irq_status |= st;
    g_irq_count++;
    MVU_STATUS = st;
}

/* ---- helpers --------------------------------------------------------------------------- */
static uint32_t checksum(const int32_t *y, unsigned n)
{
    uint32_t acc = 0;
    for (unsigned i = 0; i < n; i++) {
        acc = (acc << 5) | (acc >> 27);
        acc ^= (uint32_t)y[i];
    }
    return acc;
}

static uint32_t pack4(const int8_t *b)
{
    return (uint32_t)(uint8_t)b[0] | ((uint32_t)(uint8_t)b[1] << 8) |
           ((uint32_t)(uint8_t)b[2] << 16) | ((uint32_t)(uint8_t)b[3] << 24);
}

/* Write case operands: matrix rows of 8 bytes (2 words), vector 2 words. */
static void put_operands(const mvu_case_t *c, uint32_t mat, uint32_t vec, uint32_t dst)
{
    for (unsigned r = 0; r < 8u; r++) {
        MEM32(mat + 8u * r) = pack4(&c->mat[r][0]);
        MEM32(mat + 8u * r + 4u) = pack4(&c->mat[r][4]);
        MEM32(dst + 4u * r) = SENTINEL;
    }
    MEM32(vec) = pack4(&c->vec[0]);
    MEM32(vec + 4u) = pack4(&c->vec[4]);
}

static void put_desc(uint32_t at, uint32_t ctl, uint32_t mat, uint32_t vec, uint32_t dst,
                     uint32_t next)
{
    MEM32(at) = ctl;
    MEM32(at + 4u) = mat;
    MEM32(at + 8u) = vec;
    MEM32(at + 12u) = dst;
    MEM32(at + 16u) = next;
}

/* Rows written as expected and the rows after them untouched. */
static int check_rows(const mvu_case_t *c, uint32_t dst, int32_t *y)
{
    int ok = 1;
    for (unsigned r = 0; r < 8u; r++) {
        uint32_t got = MEM32(dst + 4u * r);
        if (r < c->rows) {
            y[r] = (int32_t)got;
            ok &= got == (uint32_t)c->expected[r];
        } else {
            ok &= got == SENTINEL;
        }
    }
    return ok;
}

/* Start a job and poll until the unit is idle. Returns STATUS, or 0 on timeout. */
static uint32_t run_poll(uint32_t desc)
{
    MVU_DESC_ADDR = desc;
    MVU_CTRL = MVU_CTRL_START;
    for (uint32_t i = 0; i < POLL_LIMIT; i++) {
        uint32_t st = MVU_STATUS;
        if ((st & MVU_ST_BUSY) == 0u) {
            return st;
        }
    }
    return 0u;
}

static void clear_status(void) { MVU_STATUS = MVU_ST_ENDS; }

/* Build the chain of all firmware cases. */
static void build_chain(void)
{
    for (unsigned k = 0; k < MVU_N_CASES; k++) {
        const mvu_case_t *c = &mvu_cases[k];
        put_operands(c, D_MAT + 64u * k, D_VEC + 8u * k, D_DST + 32u * k);
        put_desc(D_DESC + 32u * k, DESC_CTL(c->rows, c->cols), D_MAT + 64u * k, D_VEC + 8u * k,
                 D_DST + 32u * k, k + 1u < MVU_N_CASES ? D_DESC + 32u * (k + 1u) : 0u);
    }
}

/* Results and write-back of the whole chain; prints one line per case if verbose. */
static int check_chain(int verbose)
{
    int all = 1;
    for (unsigned k = 0; k < MVU_N_CASES; k++) {
        const mvu_case_t *c = &mvu_cases[k];
        int32_t y[8];
        int ok = check_rows(c, D_DST + 32u * k, y);
        ok &= MEM32(D_DESC + 32u * k) == DESC_WB(DESC_CTL(c->rows, c->cols), 0u);
        ok &= checksum(y, c->rows) == c->checksum;
        if (verbose) {
            puts_("case ");
            put_dec2(k);
            putc_(' ');
            put_dec(c->rows);
            putc_('x');
            put_dec(c->cols);
            putc_(' ');
            put_hex(c->checksum);
            result(ok);
        }
        all &= ok;
    }
    return all;
}

/* ---- tests ------------------------------------------------------------------------------ */
static void test_defaults(void)
{
    int ok = 1;
    for (uint32_t off = 0x04u; off <= 0x20u; off += 4u) {
        ok &= REG32(MVU_BASE + off) == 0u;
    }
    puts_("power-on defaults");
    result(ok);
}

static void test_chain_poll(void)
{
    build_chain();
    uint32_t st = run_poll(D_DESC);
    uint32_t n = MVU_DONE_COUNT;
    int ok = check_chain(1);
    puts_("chain poll: ");
    put_dec(n);
    puts_(" done");
    result(ok && st == MVU_ST_DONE && n == MVU_N_CASES);
    clear_status();
}

/* Wait for the MVU interrupt (the handler counts it). Three builds of this function:
 *
 * default     spin on the flag with the line unmasked. No sleep, so no lost wakeup.
 *             This is the shared binary: Renode 1.17.1's PicoRV32 never wakes from
 *             waitirq (see PROBLEMS.md), so a sleeping wait would hang there.
 * SLEEP_WAIT  the low-power way on the real core: keep the line masked while checking
 *             the flag, sleep with waitirq (on PicoRV32 it returns on a pending IRQ,
 *             even a masked one), then unmask so the handler runs. RTL only.
 * RACY_WAIT   wrong on purpose: check, then sleep with the line unmasked. The IRQ
 *             arrives in between and is handled, then waitirq waits for one that never
 *             comes. The delay widens the window so this happens on every run. RTL only,
 *             negative control for the SoC bench's watchdog. */
static void wait_irq(void)
{
#if defined(RACY_WAIT)
    (void)picorv32_maskirq(~IRQ_MVU);
    if (g_irq_count == 0u) {
        for (volatile uint32_t i = 0; i < 2000u; i++) {
        }
        (void)picorv32_waitirq();
    }
#elif defined(SLEEP_WAIT)
    for (;;) {
        (void)picorv32_maskirq(~0u);
        if (g_irq_count != 0u) {
            break;
        }
        (void)picorv32_waitirq();
        (void)picorv32_maskirq(~IRQ_MVU);   /* the pending IRQ is taken here */
    }
#else
    (void)picorv32_maskirq(~IRQ_MVU);
    while (g_irq_count == 0u) {
    }
#endif
    (void)picorv32_maskirq(~0u);
}

static void test_chain_irq(void)
{
    build_chain();
    g_irq_count = 0u;
    g_irq_status = 0u;
    (void)picorv32_maskirq(~0u);
    MVU_IRQ_EN = MVU_ST_ENDS;
    MVU_DESC_ADDR = D_DESC;
    MVU_CTRL = MVU_CTRL_START;
    wait_irq();
    MVU_IRQ_EN = 0u;
    int ok = check_chain(0);
    puts_("chain irq: ");
    put_dec(MVU_DONE_COUNT);
    puts_(" done, ");
    put_dec(g_irq_count);
    puts_(" irq");
    result(ok && g_irq_count == 1u && g_irq_status == MVU_ST_DONE &&
           (MVU_STATUS & MVU_ST_ENDS) == 0u);
}

static void test_w1c(void)
{
    const mvu_case_t *c = &mvu_cases[0];
    put_operands(c, D_MAT, D_ONE_V, D_ONE_Y);
    put_desc(D_ONE, DESC_CTL(1, 1), D_MAT, D_ONE_V, D_ONE_Y, 0u);
    int ok = run_poll(D_ONE) == MVU_ST_DONE;
    MVU_STATUS = 0u;                              /* writing 0 keeps DONE */
    ok &= MVU_STATUS == MVU_ST_DONE;
    MVU_STATUS = MVU_ST_ERR | MVU_ST_ABORTED;     /* other bits keep DONE */
    ok &= MVU_STATUS == MVU_ST_DONE;
    MVU_CTRL = MVU_CTRL_ABORT;                    /* ABORT while idle: ignored */
    ok &= MVU_STATUS == MVU_ST_DONE;
    MVU_STATUS = MVU_ST_DONE;                     /* W1C */
    ok &= MVU_STATUS == 0u;
    puts_("status write-1-to-clear");
    result(ok);
}

/* One faulty job: expected STATUS ERR, ERR_CODE, ERR_ADDR, and the write-back. */
static void error_case(const char *name, uint32_t ctl, uint32_t mat, uint32_t vec,
                       uint32_t dst, uint32_t code, uint32_t err_addr, uint32_t wb)
{
    const mvu_case_t *c = &mvu_cases[0];
    put_operands(c, D_MAT, D_ONE_V, D_ONE_Y);
    put_desc(D_ONE, ctl, mat, vec, dst, 0u);
    uint32_t st = run_poll(D_ONE);
    int ok = st == MVU_ST_ERR && MVU_ERR_CODE == code && MVU_ERR_ADDR == err_addr &&
             MVU_DONE_COUNT == 0u && MEM32(D_ONE) == wb;
    puts_("error ");
    puts_(name);
    puts_(" at ");
    put_hex(MVU_ERR_ADDR);
    result(ok);
    clear_status();
}

static void test_errors(void)
{
    uint32_t ctl = DESC_CTL(8, 8);
    error_case("bad-dim", DESC_CTL(0, 8), D_MAT, D_ONE_V, D_ONE_Y, MVU_ERR_BAD_DIM, D_ONE,
               DESC_WB(DESC_CTL(0, 8), MVU_ERR_BAD_DIM));
    error_case("misaligned", ctl, D_MAT + 2u, D_ONE_V, D_ONE_Y, MVU_ERR_MISALIGNED, D_MAT + 2u,
               DESC_WB(ctl, MVU_ERR_MISALIGNED));
    error_case("not-owned", ctl & ~DESC_OWN, D_MAT, D_ONE_V, D_ONE_Y, MVU_ERR_NOT_OWNED, D_ONE,
               ctl & ~DESC_OWN);
    /* matrix 0xFFF8..0x10037: the burst after the 4 KB split leaves the window */
    error_case("bus-read", ctl, DMA_LIMIT - 8u, D_ONE_V, D_ONE_Y, MVU_ERR_BUS, DMA_LIMIT,
               DESC_WB(ctl, MVU_ERR_BUS));
    error_case("bus-write", ctl, D_MAT, D_ONE_V, DMA_LIMIT, MVU_ERR_BUS, DMA_LIMIT,
               DESC_WB(ctl, MVU_ERR_BUS));
}

static void test_cross_4k(void)
{
    const mvu_case_t *c = &mvu_cases[MVU_N_CASES - 1u];
    int32_t y[8];
    put_operands(c, D_CROSS, D_ONE_V, D_ONE_Y);
    put_desc(D_ONE, DESC_CTL(c->rows, c->cols), D_CROSS, D_ONE_V, D_ONE_Y, 0u);
    uint32_t st = run_poll(D_ONE);
    int ok = st == MVU_ST_DONE && check_rows(c, D_ONE_Y, y) && checksum(y, c->rows) == c->checksum;
    puts_("matrix across a 4 KB boundary");
    result(ok);
    clear_status();
}

/* Abort a chain of 8 big jobs right after START. Printed: invariants only, because how
 * far the chain got depends on the target's timing. */
static void test_abort(void)
{
    const unsigned n = 8u;
    const mvu_case_t *c = &mvu_cases[0];   /* 8x8 */
    for (unsigned k = 0; k < n; k++) {
        put_operands(c, D_MAT + 64u * k, D_VEC + 8u * k, D_DST + 32u * k);
        put_desc(D_DESC + 32u * k, DESC_CTL(8, 8), D_MAT + 64u * k, D_VEC + 8u * k,
                 D_DST + 32u * k, k + 1u < n ? D_DESC + 32u * (k + 1u) : 0u);
    }
    MVU_DESC_ADDR = D_DESC;
    MVU_CTRL = MVU_CTRL_START;
    MVU_CTRL = MVU_CTRL_ABORT;
    uint32_t st = 0u;
    for (uint32_t i = 0; i < POLL_LIMIT && ((st = MVU_STATUS) & MVU_ST_BUSY) != 0u; i++) {
    }
    uint32_t done = MVU_DONE_COUNT;
    int ok = st == MVU_ST_ABORTED && done < n;
    /* finished jobs written back and complete, the rest still owned by the MVU */
    for (unsigned k = 0; k < n; k++) {
        int32_t y[8];
        uint32_t ctl = MEM32(D_DESC + 32u * k);
        if (k < done) {
            ok &= ctl == DESC_WB(DESC_CTL(8, 8), 0u) && check_rows(c, D_DST + 32u * k, y);
        } else {
            ok &= ctl == DESC_CTL(8, 8);
        }
    }
    clear_status();
    /* the next job after an abort runs clean */
    put_desc(D_DESC, DESC_CTL(8, 8), D_MAT, D_VEC, D_DST, 0u);
    ok &= run_poll(D_DESC) == MVU_ST_DONE && MVU_DONE_COUNT == 1u;
    puts_("abort of a running chain");
    result(ok);
    clear_status();
}

int main(void)
{
    UART_CLKDIV = 4u;
    puts_("vp-same-firmware: MVU v2 test\n");
    uint32_t id = MVU_ID;
    puts_("mvu id ");
    put_hex(id);
    result(id == MVU_ID_V2);

    test_defaults();
    test_chain_poll();
    test_chain_irq();
    test_w1c();
    test_errors();
    test_cross_4k();
    test_abort();

    puts_(g_pass == g_total ? "RESULT: PASS " : "RESULT: FAIL ");
    put_dec(g_pass);
    putc_('/');
    put_dec(g_total);
    putc_('\n');
    return g_pass == g_total ? 0 : 1;
}
