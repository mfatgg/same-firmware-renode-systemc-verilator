# MVU: matrix-vector unit, register spec v1

A tiny memory-mapped int8 matrix-vector accelerator with a DMA-style register
interface. It is a digital stand-in for an in-memory-compute style accelerator: the
CPU sets up descriptors, starts the unit, and the unit fetches its operands from
system memory itself and writes the result back.

One spec, three implementations that must agree bit for bit:
- `spec/golden.py`: Python golden model (reference);
- `systemc/mvu.cpp`: SystemC TLM-2.0 loosely timed model (used inside Renode);
- `rtl/mvu.sv`: SystemVerilog RTL (used in the Verilator SoC simulation).

## Operation

    y[r] = sum over c < COLS of sext8(M[MAT_ADDR + 8*r + c]) * sext8(V[VEC_ADDR + c])
    for r < ROWS, each y[r] written as int32 little-endian to DST_ADDR + 4*r

- Matrix rows have a fixed stride of 8 bytes; row r always starts at `MAT_ADDR + 8*r`.
- The unit reads whole 32-bit words: 2 words per matrix row and 2 words of vector,
  even when `COLS < 8`. Bytes beyond `COLS` are read but ignored.
- The largest magnitude is 8 * 128 * 128 = 131072, so no overflow is possible.

## Registers (base 0x0400_0000, 32-bit access only)

| Offset | Name | Access | Bits |
|---|---|---|---|
| 0x00 | ID | RO | `0x4D56_5501` ("MVU", version 1) |
| 0x04 | CTRL | WO | bit 0 START: write 1 to start. Ignored while BUSY. Reads as 0 |
| 0x08 | STATUS | RO | bit 0 BUSY, bit 1 DONE, bit 2 ERR. START clears DONE and ERR |
| 0x0C | MAT_ADDR | RW | byte address of the matrix, must be 4-byte aligned |
| 0x10 | VEC_ADDR | RW | byte address of the vector, must be 4-byte aligned |
| 0x14 | DST_ADDR | RW | byte address of the result, must be 4-byte aligned |
| 0x18 | DIM | RW | [3:0] ROWS, [11:8] COLS; valid values 1..8. Other bits read 0 |
| 0x1C | CYCLES | RO | busy time of the last operation, in implementation clock cycles (model: annotated estimate; RTL: measured). Not comparable across implementations |

Reset values: all RW registers 0, STATUS 0, CYCLES 0.

## Errors

At START the unit checks: ROWS in 1..8, COLS in 1..8, and the three addresses 4-byte
aligned. If any check fails it sets STATUS = DONE | ERR at once, makes **no** bus
access and writes nothing.

Bus errors (an address outside memory) are not detected in v1.

## Usage (firmware)

1. Write MAT_ADDR, VEC_ADDR, DST_ADDR, DIM.
2. Write CTRL = 1.
3. Poll STATUS until DONE (bit 1). Check ERR (bit 2).
