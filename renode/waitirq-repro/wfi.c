/* Minimal repro: does Renode's PicoRV32 wake from waitirq?
 * Unmask the timer IRQ (line 0), arm the PicoRV32 timer, sleep with waitirq.
 * Renode 1.17.1: never prints "woke". Replace waitirq with a spin on `hits`: passes. */
#include <stdint.h>

#include "platform.h"

static volatile uint32_t hits;

void irq_handler(void);
void irq_handler(void) { hits++; }

static void puts_(const char *s)
{
    while (*s) {
        UART_DATA = (uint8_t)*s++;
    }
}

int main(void)
{
    uint32_t ticks = 1000u, old;
    puts_("start\n");
    (void)picorv32_maskirq(~1u);
    __asm__ volatile(".insn r 0x0B, 6, 5, %0, %1, zero" : "=r"(old) : "r"(ticks));  /* timer */
    (void)old;
    (void)picorv32_waitirq();
    puts_(hits != 0u ? "woke, handler ran\n" : "woke, no handler\n");
    return 0;
}
