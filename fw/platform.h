/* Memory map shared by Renode (the renode/ platform files), the RTL SoC (rtl/soc.sv) and the spec
 * (spec/mvu.md). */
#pragma once
#include <stdint.h>

#define REG32(addr) (*(volatile uint32_t *)(addr))
#define MEM32(addr) (*(volatile uint32_t *)(uintptr_t)(addr))

#define UART_CLKDIV REG32(0x02000004u)   /* PicoSoC simpleuart */
#define UART_DATA   REG32(0x02000008u)

#define MVU_BASE       0x04000000u
#define MVU_ID         REG32(MVU_BASE + 0x00u)
#define MVU_CTRL       REG32(MVU_BASE + 0x04u)
#define MVU_STATUS     REG32(MVU_BASE + 0x08u)
#define MVU_IRQ_EN     REG32(MVU_BASE + 0x0Cu)
#define MVU_DESC_ADDR  REG32(MVU_BASE + 0x10u)
#define MVU_ERR_CODE   REG32(MVU_BASE + 0x14u)
#define MVU_ERR_ADDR   REG32(MVU_BASE + 0x18u)
#define MVU_DONE_COUNT REG32(MVU_BASE + 0x1Cu)
#define MVU_CYCLES     REG32(MVU_BASE + 0x20u)

#define MVU_ID_V2         0x4D565502u
#define MVU_CTRL_START    1u
#define MVU_CTRL_ABORT    2u
#define MVU_ST_BUSY       1u
#define MVU_ST_DONE       2u
#define MVU_ST_ERR        4u
#define MVU_ST_ABORTED    8u
#define MVU_ST_ENDS       (MVU_ST_DONE | MVU_ST_ERR | MVU_ST_ABORTED)

#define MVU_ERR_BAD_DIM    1u
#define MVU_ERR_MISALIGNED 2u
#define MVU_ERR_BUS        3u
#define MVU_ERR_NOT_OWNED  4u

/* Descriptor (5 words, word aligned). */
#define DESC_OWN          0x80000000u
#define DESC_CTL(rows, cols) (DESC_OWN | ((uint32_t)(rows) & 0xFu) | (((uint32_t)(cols) & 0xFu) << 8))
#define DESC_WB(ctl, code) (((ctl) & 0x0F0Fu) | ((uint32_t)(code) << 24))

#define DMA_LIMIT 0x00010000u   /* the MVU's DMA window ends here (bus error above) */
#define DMA_AREA  0x00008000u   /* firmware buffers for the MVU: 0x8000..0xBFFF */

/* PicoRV32 interrupt line of the MVU and the custom IRQ instructions. */
#define IRQ_MVU (1u << 4)

static inline uint32_t picorv32_maskirq(uint32_t mask)   /* 1 = masked; returns old */
{
    uint32_t old;
    __asm__ volatile(".insn r 0x0B, 6, 3, %0, %1, zero" : "=r"(old) : "r"(mask) : "memory");
    return old;
}

static inline uint32_t picorv32_waitirq(void)            /* sleep until an IRQ is pending */
{
    uint32_t pending;
    __asm__ volatile(".insn r 0x0B, 4, 4, %0, zero, zero" : "=r"(pending) : : "memory");
    return pending;
}
