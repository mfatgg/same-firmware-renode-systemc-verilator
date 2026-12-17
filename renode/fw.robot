*** Settings ***
Documentation       Runs the unchanged firmware binary on the Renode platform, with the MVU
...                 either as a SystemC TLM-2.0 model or as verilated RTL, and saves the
...                 console log of each run.

*** Variables ***
${FW_BIN}           ${CURDIR}/../build/fw.bin
${SC_BIN}           ${CURDIR}/../build/systemc/mvu_renode
${RTL_BIN}          ${CURDIR}/../build/obj_cosim/Vmvu_axi
${LOG_DIR}          ${CURDIR}/../build
${RESC}             ${CURDIR}/soc.resc

*** Keywords ***
Run Firmware
    [Arguments]                     ${repl}  ${mvu_setup}  ${log}
    Execute Command                 $fw_bin=@${FW_BIN}
    Execute Command                 $repl=@${CURDIR}/${repl}
    Execute Script                  ${RESC}
    Execute Command                 ${mvu_setup}
    Execute Command                 sysbus.uart CreateFileBackend @${LOG_DIR}/${log} true
    Create Terminal Tester          sysbus.uart  timeout=120
    Start Emulation
    Wait For Line On Uart           vp-same-firmware: MVU v2 test
    Wait For Line On Uart           mvu id 0x4d565502 ok
    Wait For Line On Uart           RESULT: PASS 24/24
    Sleep                           0.5s
    ${code}=                        Execute Command  sysbus ReadDoubleWord 0x5000000
    Should Be Equal As Numbers      ${code}  0

*** Test Cases ***
Firmware Passes On Renode With SystemC MVU
    Run Firmware                    soc.repl  sysbus.mvu SystemCExecutablePath @${SC_BIN}  renode.log

Firmware Passes On Renode With Verilated RTL MVU
    [Tags]                          rtl-cosim
    Run Firmware                    soc_rtl.repl  sysbus.mvu SimulationFilePathLinux @${RTL_BIN}  renode-rtl.log
