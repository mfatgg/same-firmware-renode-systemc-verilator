// vp-same-firmware SoC: PicoRV32 + SRAM + simpleuart + MVU + test finisher.
// Memory map (same as renode/soc.repl and fw/platform.h):
//   0x0000_0000  SRAM, SRAM_BYTES (code, data, stack)
//   0x0200_0004  simpleuart clock divider
//   0x0200_0008  simpleuart data
//   0x0400_0000  MVU registers (0x24 bytes)
//   0x0500_0000  test finisher (write: 0 = pass, else fail code)
// MVU DMA path: mvu (AXI4 manager) -> axi_window (DECERR at and above SRAM_BYTES,
// random stalls if MEM_STALL) -> axi_sram -> 2:1 arbiter with the CPU (MVU first).
// MVU interrupt: PicoRV32 IRQ line 4, level-sensitive (LATCHED_IRQ bit 4 = 0).
module soc #(
    parameter int    SRAM_BYTES = 65536,
    parameter int    MEM_STALL  = 1,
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

    logic        mvu_irq;

    // Unused CPU outputs (look-ahead, PCPI, EOI, trace) are left open on purpose.
    /* verilator lint_off PINCONNECTEMPTY */
    picorv32 #(
        .ENABLE_MUL(1),
        .ENABLE_DIV(1),
        .COMPRESSED_ISA(0),
        .ENABLE_IRQ(1),
        .ENABLE_IRQ_QREGS(1),
        .ENABLE_IRQ_TIMER(0),
        .LATCHED_IRQ(32'hFFFF_FFEF),   // line 4 (MVU) level-sensitive, see PROBLEMS.md
        .PROGADDR_RESET(32'h0000_0000),
        .PROGADDR_IRQ(32'h0000_0010),
        .STACKADDR(SRAM_BYTES)
    ) u_cpu (
        .clk, .resetn(rst_n),
        .trap(),
        .mem_valid, .mem_instr, .mem_ready, .mem_addr, .mem_wdata, .mem_wstrb, .mem_rdata,
        .mem_la_read(), .mem_la_write(), .mem_la_addr(), .mem_la_wdata(), .mem_la_wstrb(),
        .pcpi_valid(), .pcpi_insn(), .pcpi_rs1(), .pcpi_rs2(),
        .pcpi_wr(1'b0), .pcpi_rd(32'b0), .pcpi_wait(1'b0), .pcpi_ready(1'b0),
        .irq({27'b0, mvu_irq, 4'b0}), .eoi(),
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

    // ---- MVU ----------------------------------------------------------------------
    logic        mvu_s_ready;
    logic [31:0] mvu_s_rdata;
    logic        m_valid, m_ready;
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic [3:0]  m_wstrb;

    // AXI between mvu and axi_window (a_*), and between axi_window and axi_sram (b_*)
    logic a_arvalid, a_arready, a_rvalid, a_rready, a_rlast, a_awvalid, a_awready;
    logic a_wvalid, a_wready, a_wlast, a_bvalid, a_bready;
    logic [31:0] a_araddr, a_rdata, a_awaddr, a_wdata;
    logic [7:0]  a_arlen, a_awlen;
    logic [1:0]  a_rresp, a_bresp;
    logic b_arvalid, b_arready, b_rvalid, b_rready, b_rlast, b_awvalid, b_awready;
    logic b_wvalid, b_wready, b_wlast, b_bvalid, b_bready;
    logic [31:0] b_araddr, b_rdata, b_awaddr, b_wdata;
    logic [7:0]  b_arlen, b_awlen;
    logic [1:0]  b_rresp, b_bresp;

    mvu u_mvu (
        .clk, .rst_n,
        .s_valid(sel_mvu), .s_addr(mem_addr[7:0]), .s_wdata(mem_wdata), .s_wstrb(mem_wstrb),
        .s_ready(mvu_s_ready), .s_rdata(mvu_s_rdata), .irq(mvu_irq),
        .m_arvalid(a_arvalid), .m_arready(a_arready), .m_araddr(a_araddr), .m_arlen(a_arlen),
        .m_rvalid(a_rvalid), .m_rready(a_rready), .m_rdata(a_rdata), .m_rresp(a_rresp),
        .m_rlast(a_rlast), .m_awvalid(a_awvalid), .m_awready(a_awready), .m_awaddr(a_awaddr),
        .m_awlen(a_awlen), .m_wvalid(a_wvalid), .m_wready(a_wready), .m_wdata(a_wdata),
        .m_wlast(a_wlast), .m_bvalid(a_bvalid), .m_bready(a_bready), .m_bresp(a_bresp)
    );

    axi_window #(.LIMIT(SRAM_BYTES), .STALL(MEM_STALL)) u_win (
        .clk, .rst_n,
        .m_arvalid(a_arvalid), .m_arready(a_arready), .m_araddr(a_araddr), .m_arlen(a_arlen),
        .m_rvalid(a_rvalid), .m_rready(a_rready), .m_rdata(a_rdata), .m_rresp(a_rresp),
        .m_rlast(a_rlast), .m_awvalid(a_awvalid), .m_awready(a_awready), .m_awaddr(a_awaddr),
        .m_awlen(a_awlen), .m_wvalid(a_wvalid), .m_wready(a_wready), .m_wdata(a_wdata),
        .m_wlast(a_wlast), .m_bvalid(a_bvalid), .m_bready(a_bready), .m_bresp(a_bresp),
        .s_arvalid(b_arvalid), .s_arready(b_arready), .s_araddr(b_araddr), .s_arlen(b_arlen),
        .s_rvalid(b_rvalid), .s_rready(b_rready), .s_rdata(b_rdata), .s_rresp(b_rresp),
        .s_rlast(b_rlast), .s_awvalid(b_awvalid), .s_awready(b_awready), .s_awaddr(b_awaddr),
        .s_awlen(b_awlen), .s_wvalid(b_wvalid), .s_wready(b_wready), .s_wdata(b_wdata),
        .s_wlast(b_wlast), .s_bvalid(b_bvalid), .s_bready(b_bready), .s_bresp(b_bresp)
    );

    axi_sram u_dma_port (
        .clk, .rst_n,
        .arvalid(b_arvalid), .arready(b_arready), .araddr(b_araddr), .arlen(b_arlen),
        .rvalid(b_rvalid), .rready(b_rready), .rdata(b_rdata), .rresp(b_rresp), .rlast(b_rlast),
        .awvalid(b_awvalid), .awready(b_awready), .awaddr(b_awaddr), .awlen(b_awlen),
        .wvalid(b_wvalid), .wready(b_wready), .wdata(b_wdata), .wlast(b_wlast),
        .bvalid(b_bvalid), .bready(b_bready), .bresp(b_bresp),
        .mem_valid(m_valid), .mem_addr(m_addr), .mem_wdata(m_wdata), .mem_wstrb(m_wstrb),
        .mem_ready(m_ready), .mem_rdata(m_rdata)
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
