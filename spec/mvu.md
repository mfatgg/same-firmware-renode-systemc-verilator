# MVU: matrix-vector unit, register spec v2

A small memory-mapped int8 matrix-vector accelerator with a descriptor-chain DMA. It
is a digital stand-in for an in-memory-compute style accelerator: the CPU builds a
chain of job descriptors in memory, starts the unit, and the unit fetches descriptors
and operands itself, writes the results back, marks each descriptor as done and raises
an interrupt at the end.

One spec, three implementations that must agree bit for bit:
- `spec/golden.py`: Python golden model (reference, also produces the test scenarios);
- `systemc/mvu.cpp`: SystemC TLM-2.0 loosely timed model (used inside Renode);
- `rtl/mvu.sv`: SystemVerilog RTL with an AXI4 manager port (Verilator SoC and Renode co-simulation).

v1 (single job, registers for the operands, polling only) is in the git history.

## Operation of one job

    y[r] = sum over c < COLS of sext8(M[MAT + 8*r + c]) * sext8(V[VEC + c])
    for r < ROWS, each y[r] written as int32 little-endian to DST + 4*r

- Matrix rows have a fixed stride of 8 bytes. The unit reads whole 32-bit words:
  2 words per matrix row and 2 words of vector, even when `COLS < 8`.
- The largest magnitude is 8 * 128 * 128 = 131072: no overflow.

## Descriptor (5 words, 4-byte aligned)

| Offset | Field | Meaning |
|---|---|---|
| +0x00 | CTL | [3:0] ROWS, [11:8] COLS, [27:24] completion code (written by the unit), bit 31 OWN (1 = the unit may process it) |
| +0x04 | MAT | byte address of the matrix (4-byte aligned) |
| +0x08 | VEC | byte address of the vector (4-byte aligned) |
| +0x0C | DST | byte address of the result (4-byte aligned) |
| +0x10 | NEXT | address of the next descriptor; 0 ends the chain |

After a descriptor the unit writes CTL back as `(CTL & 0x0F0F) | (code << 24)`: OWN is
cleared, the dims stay, the code says how it ended (0 = ok).

## Registers (base 0x0400_0000, 32-bit access only)

A write with fewer than four byte lanes is ignored. START latches DESC_ADDR: a later
write to DESC_ADDR does not change the running chain.

| Offset | Name | Access | Bits |
|---|---|---|---|
| 0x00 | ID | RO | `0x4D56_5502` ("MVU", version 2) |
| 0x04 | CTRL | WO | bit 0 START (ignored while BUSY), bit 1 ABORT (ignored while idle). Reads 0 |
| 0x08 | STATUS | RO / W1C | bit 0 BUSY (RO); bit 1 DONE, bit 2 ERR, bit 3 ABORTED: set by the unit, cleared by writing 1 to the bit. START clears bits 1–3 |
| 0x0C | IRQ_EN | RW | bits 1–3 enable the interrupt for DONE, ERR, ABORTED. Other bits read 0 |
| 0x10 | DESC_ADDR | RW | address of the first descriptor |
| 0x14 | ERR_CODE | RO | 0 none, 1 BAD_DIM, 2 MISALIGNED, 3 BUS_ERROR, 4 NOT_OWNED. Cleared by START |
| 0x18 | ERR_ADDR | RO | address that caused the error (see below). Cleared by START |
| 0x1C | DONE_COUNT | RO | descriptors completed since START |
| 0x20 | CYCLES | RO | busy time of the last run in implementation clock cycles (model: annotated estimate; RTL: measured). Not comparable across implementations |

Reset values: every register 0 except ID. Reserved offsets read 0, writes are ignored.

**Interrupt:** one level-sensitive line, `irq = |(STATUS[3:1] & IRQ_EN[3:1])`. It stays
high until software clears the STATUS bit (W1C) or the enable.

## Processing a chain

START latches DESC_ADDR into the current pointer D and sets BUSY. Then, per descriptor:

1. If ABORT was written since the last step: set ABORTED, stop. (Abort takes effect at
   descriptor boundaries; the descriptor in progress always completes.)
2. D not 4-byte aligned: error MISALIGNED, ERR_ADDR = D, no bus access, stop.
3. Read the 5 descriptor words (one burst, split at 4 KB). A bus error stops with
   BUS_ERROR, ERR_ADDR = first address of the failing burst.
4. OWN = 0: error NOT_OWNED, ERR_ADDR = D, stop. Nothing is written.
5. ROWS or COLS outside 1..8: error BAD_DIM, ERR_ADDR = D.
6. MAT, VEC, DST checked in this order; the first one not 4-byte aligned: error
   MISALIGNED, ERR_ADDR = that address.
7. Read the matrix (2 × ROWS words from MAT), then the vector (2 words from VEC). A bus
   error: BUS_ERROR, ERR_ADDR = first address of the failing burst. Nothing is written to DST.
8. Write ROWS result words to DST. A bus error: BUS_ERROR as above.
9. Write CTL back with code 0, increment DONE_COUNT.
10. NEXT = 0: set DONE, stop. Else D = NEXT, go to 1.

Errors in steps 5–8 also write CTL back with their code (the descriptor itself is
readable). Errors in steps 2–4 write nothing. If the CTL write-back itself gets a bus
error (not possible with the SoC's window, as D was just read), the chain stops with
BUS_ERROR, ERR_ADDR = D, and DONE_COUNT is not incremented. Every error sets ERR (not DONE) and stops
the chain; BUSY drops at the same time as the final STATUS bit is set.

## Bus rules (AXI4 manager in the RTL; the same rules in the model)

- INCR bursts of 32-bit beats, at most 16 beats, one transaction in flight (an RTL
  assertion checks it). The SoC's AXI window itself keeps response order with several
  bursts outstanding (`tb/tb_window.sv`).
- A burst never crosses a 4 KB boundary: an access that would is split into two bursts
  at the boundary. The split is visible in ERR_ADDR when the second half fails.
- The DMA reaches the SRAM (0x0000_0000 – 0x0000_FFFF). The interconnect answers any
  burst at or above 0x0001_0000 with DECERR (all beats), without touching memory. As the
  SRAM size is a multiple of 4 KB, a burst is either fully inside or fully outside.
- On an error response the unit still accepts all beats of that burst (as AXI requires)
  and issues no further bursts.

## Usage (firmware)

1. Build the descriptors (OWN = 1) and link them with NEXT.
2. Write DESC_ADDR, IRQ_EN; write CTRL = START.
3. Wait for DONE, ERR or ABORTED (poll STATUS, or wait for the interrupt), then clear
   it by writing the bit back to STATUS.
4. Check each descriptor's completion code, ERR_CODE / ERR_ADDR, DONE_COUNT.

Interrupt waiting without a lost wakeup (PicoRV32): mask the interrupt, check the
"done" flag, `waitirq` (returns at once if the interrupt is already pending, even when
masked), then unmask. Checking the flag while unmasked and then waiting can sleep forever
if the interrupt arrives in between (see `PROBLEMS.md`).
