*** Settings ***
Documentation       PicoRV32 waitirq with an unmasked timer IRQ (renode/waitirq-repro/wfi.c).

*** Variables ***
${WFI_BIN}          ${CURDIR}/../../build/wfi.bin

*** Test Cases ***
Waitirq Wakes On Timer IRQ
    Execute Command                 mach create
    Execute Command                 machine LoadPlatformDescription @${CURDIR}/../soc_base.repl
    Execute Command                 sysbus LoadBinary @${WFI_BIN} 0x0
    Execute Command                 cpu PC 0x0
    Create Terminal Tester          sysbus.uart  timeout=20
    Start Emulation
    Wait For Line On Uart           start
    Wait For Line On Uart           woke
