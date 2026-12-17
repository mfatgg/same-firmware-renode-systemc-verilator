/* Memory map shared by Renode (renode/soc.repl) and the RTL SoC (rtl/soc.sv). */
#pragma once
#include <stdint.h>

#define REG32(addr) (*(volatile uint32_t *)(addr))

#define UART_CLKDIV REG32(0x02000004u)   /* PicoSoC simpleuart */
#define UART_DATA   REG32(0x02000008u)

#define MVU_BASE     0x04000000u
#define MVU_ID       REG32(MVU_BASE + 0x00u)
#define MVU_CTRL     REG32(MVU_BASE + 0x04u)
#define MVU_STATUS   REG32(MVU_BASE + 0x08u)
#define MVU_MAT_ADDR REG32(MVU_BASE + 0x0Cu)
#define MVU_VEC_ADDR REG32(MVU_BASE + 0x10u)
#define MVU_DST_ADDR REG32(MVU_BASE + 0x14u)
#define MVU_DIM      REG32(MVU_BASE + 0x18u)
#define MVU_CYCLES   REG32(MVU_BASE + 0x1Cu)

#define MVU_ID_V1        0x4D565501u
#define MVU_CTRL_START   1u
#define MVU_STATUS_BUSY  1u
#define MVU_STATUS_DONE  2u
#define MVU_STATUS_ERR   4u
#define MVU_DIM_VAL(rows, cols) (((uint32_t)(rows) & 0xFu) | (((uint32_t)(cols) & 0xFu) << 8))
