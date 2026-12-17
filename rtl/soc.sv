// vp-same-firmware SoC: PicoRV32 + SRAM + simpleuart + MVU + test finisher.
// Memory map (same as renode/soc.repl and fw/platform.h):
//   0x0000_0000  SRAM, SRAM_BYTES (code, data, stack)
//   0x0200_0004  simpleuart clock divider
//   0x0200_0008  simpleuart data
//   0x0400_0000  MVU registers (0x20 bytes)
//   0x0500_0000  test finisher (write: 0 = pass, else fail code)
// The MVU's DMA master shares the SRAM with the CPU through a 2:1 arbiter (MVU first).
module soc #(
    parameter int    SRAM_BYTES = 65536,
    parameter        INIT_FILE  = ""  // untyped: Yosys has no "string" parameters
) (
    input  logic        clk,
    input  logic        rst_n,
    output logic        ser_tx,
    input  logic        ser_rx,
    output logic        finish_valid,
    output logic [31:0] finish_code
);
    localparam int WORDS = SRAM_BYTES / 4;
    localparam int AW = $clog2(WORDS);

    // ---- CPU ------------------------------------------------------------------
    logic        mem_valid, mem_ready;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        mem_instr;  // instruction-fetch flag: not needed by this SoC
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  mem_wstrb;

    // Unused CPU outputs (look-ahead, PCPI, IRQ, trace) are left open on purpose.
    /* verilator lint_off PINCONNECTEMPTY */
    picorv32 #(
        .ENABLE_MUL(1),
        .ENABLE_DIV(1),
        .COMPRESSED_ISA(0),
        .ENABLE_IRQ(0),
        .PROGADDR_RESET(32'h0000_0000),
        .STACKADDR(SRAM_BYTES)
    ) u_cpu (
        .clk, .resetn(rst_n),
        .trap(),
        .mem_valid, .mem_instr, .mem_ready, .mem_addr, .mem_wdata, .mem_wstrb, .mem_rdata,
        .mem_la_read(), .mem_la_write(), .mem_la_addr(), .mem_la_wdata(), .mem_la_wstrb(),
        .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(),
        .pcpi_wr(1'b0), .pcpi_rd(32'b0), .pcpi_wait(1'b0), .pcpi_ready(1'b0),
        .irq(32'b0), .eoi(),
        .trace_valid(), .trace_data()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---- address decode ---------------------------------------------------------
    wire sel_sram   = mem_valid && mem_addr < SRAM_BYTES;
    wire sel_div    = mem_valid && mem_addr == 32'h0200_0004;
    wire sel_dat    = mem_valid && mem_addr == 32'h0200_0008;
    wire sel_mvu    = mem_valid && mem_addr[31:8] == 24'h04_0000;
    wire sel_finish = mem_valid && mem_addr == 32'h0500_0000;
    wire sel_none   = mem_valid && !(sel_sram || sel_div || sel_dat || sel_mvu || sel_finish);

    // ---- MVU --------------------------------------------------------------------
    logic        mvu_s_ready;
    logic [31:0] mvu_s_rdata;
    logic        m_valid, m_ready;
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic [3:0]  m_wstrb;

    mvu u_mvu (
        .clk, .rst_n,
        .s_valid(sel_mvu), .s_addr(mem_addr[7:0]), .s_wdata(mem_wdata), .s_wstrb(mem_wstrb),
        .s_ready(mvu_s_ready), .s_rdata(mvu_s_rdata),
        .m_valid, .m_addr, .m_wdata, .m_wstrb, .m_ready, .m_rdata
    );

    // ---- SRAM with 2:1 arbiter; one access per two cycles per requester -------
    logic [31:0] sram[WORDS];
    logic        pending;       // an access was done last cycle; answer now
    logic        grant_mvu;     // whom the pending answer belongs to
    logic [31:0] sram_q;

    initial begin
        if (INIT_FILE != "") $readmemh(INIT_FILE, sram);
    end

    wire take_mvu = !pending && m_valid;
    wire take_cpu = !pending && !m_valid && sel_sram;
    wire [AW-1:0] idx = take_mvu ? m_addr[AW+1:2] : mem_addr[AW+1:2];
    wire [3:0]    be  = take_mvu ? m_wstrb : mem_wstrb;
    wire [31:0]   wd  = take_mvu ? m_wdata : mem_wdata;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            pending   <= 1'b0;
            grant_mvu <= 1'b0;
        end else begin
            pending <= take_mvu || take_cpu;
            if (take_mvu || take_cpu) grant_mvu <= take_mvu;
        end
        if (take_mvu || take_cpu) begin
            sram_q <= sram[idx];
            for (int b = 0; b < 4; b++)
                if (be[b]) sram[idx][8*b +: 8] <= wd[8*b +: 8];
        end
    end

    assign m_ready = pending && grant_mvu;
    assign m_rdata = sram_q;
    wire cpu_sram_ready = pending && !grant_mvu;

    // ---- UART -----------------------------------------------------------------
    logic [31:0] div_do, dat_do;
    logic        dat_wait;

    simpleuart u_uart (
        .clk, .resetn(rst_n),
        .ser_tx, .ser_rx,
        .reg_div_we(sel_div ? mem_wstrb : 4'b0),
        .reg_div_di(mem_wdata),
        .reg_div_do(div_do),
        .reg_dat_we(sel_dat ? mem_wstrb[0] : 1'b0),
        .reg_dat_re(sel_dat && mem_wstrb == 4'b0),
        .reg_dat_di(mem_wdata),
        .reg_dat_do(dat_do),
        .reg_dat_wait(dat_wait)
    );

    // ---- finisher ---------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            finish_valid <= 1'b0;
            finish_code  <= '0;
        end else if (sel_finish && |mem_wstrb) begin
            finish_valid <= 1'b1;
            finish_code  <= mem_wdata;
        end
    end

    // ---- CPU read mux and ready ---------------------------------------------------
    always_comb begin
        mem_ready = 1'b0;
        mem_rdata = 32'b0;
        if (cpu_sram_ready) begin
            mem_ready = 1'b1;
            mem_rdata = sram_q;
        end else if (sel_div) begin
            mem_ready = 1'b1;
            mem_rdata = div_do;
        end else if (sel_dat) begin
            mem_ready = !dat_wait;
            mem_rdata = dat_do;
        end else if (sel_mvu) begin
            mem_ready = mvu_s_ready;
            mem_rdata = mvu_s_rdata;
        end else if (sel_finish || sel_none) begin
            mem_ready = 1'b1;
        end
    end

`ifndef SYNTHESIS
    // The CPU never gets an SRAM answer it did not ask for.
    a_cpu_ack: assert property (@(posedge clk) disable iff (!rst_n) cpu_sram_ready |-> sel_sram);
    // MVU DMA stays inside SRAM.
    a_dma_range: assert property (@(posedge clk) disable iff (!rst_n) m_valid |-> m_addr < SRAM_BYTES);
`endif
endmodule
