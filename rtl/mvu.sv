// MVU v2: int8 matrix-vector unit with a descriptor-chain DMA (spec/mvu.md).
//
// Register port: PicoRV32-native style (valid/ready), answered in the same cycle.
// Manager port:  AXI4 subset: INCR bursts of 32-bit beats (size 2), at most 16 beats,
//                split at 4 KB boundaries, one transaction in flight. Burst type, size,
//                IDs and the other constant AXI fields are tied off by the wrapper.
// irq:           level, |(STATUS[3:1] & IRQ_EN[3:1]).
//
// Plain Verilog-2005 style inside functions (no casts, no "return", no "int"): the
// same file must parse in Verilator, Yosys 0.33 (Ubuntu 24.04) and Yosys 0.70.
//
// Planted bugs for the mutation table (README): define one of MVU_PLANTED_BUG,
// MUT_NO_4K_SPLIT, MUT_W1C_CLEARS_ALL, MUT_ABORT_IGNORED, MUT_ERRADDR_DESC, MUT_OWN_IGNORED.
module mvu (
    input  logic        clk,
    input  logic        rst_n,
    // register port (offset only)
    input  logic        s_valid,
    input  logic [7:0]  s_addr,
    input  logic [31:0] s_wdata,
    input  logic [3:0]  s_wstrb,
    output logic        s_ready,
    output logic [31:0] s_rdata,
    output logic        irq,
    // AXI4 manager, read
    output logic        m_arvalid,
    input  logic        m_arready,
    output logic [31:0] m_araddr,
    output logic [7:0]  m_arlen,
    input  logic        m_rvalid,
    output logic        m_rready,
    input  logic [31:0] m_rdata,
    /* verilator lint_off UNUSEDSIGNAL */  // resp[0] (EXOKAY) is irrelevant: bit 1 = error
    input  logic [1:0]  m_rresp,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic        m_rlast,
    // AXI4 manager, write
    output logic        m_awvalid,
    input  logic        m_awready,
    output logic [31:0] m_awaddr,
    output logic [7:0]  m_awlen,
    output logic        m_wvalid,
    input  logic        m_wready,
    output logic [31:0] m_wdata,
    output logic        m_wlast,
    input  logic        m_bvalid,
    output logic        m_bready,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]  m_bresp
    /* verilator lint_on UNUSEDSIGNAL */
);
    localparam logic [31:0] ID = 32'h4D56_5502;
    localparam logic [7:0] A_ID = 8'h00, A_CTRL = 8'h04, A_STATUS = 8'h08, A_IRQ_EN = 8'h0C,
                           A_DESC = 8'h10, A_ERR_CODE = 8'h14, A_ERR_ADDR = 8'h18,
                           A_DONE_COUNT = 8'h1C, A_CYCLES = 8'h20;
    localparam logic [2:0] E_NONE = 3'd0, E_BAD_DIM = 3'd1, E_MISALIGNED = 3'd2,
                           E_BUS = 3'd3, E_NOT_OWNED = 3'd4;

    // ---- sequencer state ------------------------------------------------------------
    typedef enum logic [3:0] {
        IDLE, D_CHECK, D_READ, D_EVAL, M_READ, V_READ, COMPUTE, Y_WRITE, WB_WRITE, FINISH
    } state_t;
    state_t state;

    logic [31:0] desc_addr_reg, irq_en, err_addr, done_count, cycles;
    logic [2:0]  err_code;
    logic        st_done, st_err, st_aborted, abort_req;
    logic [31:0] d_ptr, d_ctl, d_mat, d_vec, d_dst, d_next;
    logic [31:0] rbuf [0:15];
    logic [31:0] vbuf [0:1];
    logic [31:0] ybuf [0:7];
    logic [3:0]  row;
    logic        pend_fail;      // the write-back ends the chain with ERR

    wire busy = state != IDLE;
    wire [3:0] rows = d_ctl[3:0];
    wire [3:0] cols = d_ctl[11:8];

    // ---- register port ------------------------------------------------------------------
    assign s_ready = s_valid;
    // 32-bit access only: a store with fewer than four byte lanes is ignored (spec)
    wire wr = s_valid && s_wstrb == 4'hF;
    wire [3:0] status = {st_aborted, st_err, st_done, busy};

    always_comb begin
        case (s_addr)
            A_ID:         s_rdata = ID;
            A_STATUS:     s_rdata = {28'b0, status};
            A_IRQ_EN:     s_rdata = irq_en;
            A_DESC:       s_rdata = desc_addr_reg;
            A_ERR_CODE:   s_rdata = {29'b0, err_code};
            A_ERR_ADDR:   s_rdata = err_addr;
            A_DONE_COUNT: s_rdata = done_count;
            A_CYCLES:     s_rdata = cycles;
            default:      s_rdata = 32'b0;
        endcase
    end

    assign irq = |(status[3:1] & irq_en[3:1]);

    wire start      = wr && s_addr == A_CTRL && s_wdata[0] && !busy;
    wire abort_wr   = wr && s_addr == A_CTRL && s_wdata[1] && busy;
    wire status_w1c = wr && s_addr == A_STATUS;

    // ---- transfer engine: one read or write of n words, split into bursts --------------
    typedef enum logic [2:0] {X_IDLE, X_AR, X_R, X_AW, X_W, X_B} xstate_t;
    xstate_t xst;
    logic        x_go, x_write, x_done, x_err;
    logic [31:0] x_addr0, x_err_addr;
    logic [4:0]  x_n;            // words to transfer (1..16)
    logic        x_to_vbuf;      // reads: target vbuf instead of rbuf
    logic        x_from_wb;      // writes: source is the write-back word
    logic [31:0] x_wb_word;
    logic [31:0] x_cur;          // start address of the current burst
    logic [4:0]  x_left;         // words not yet requested
    logic [4:0]  x_idx;          // buffer index of the next beat
    logic [4:0]  x_beats;        // beats of the current burst
    logic [4:0]  x_beat;         // beats done in the current burst
    logic        x_burst_err;

    // beats of the next burst: min(left, 16, words to the end of the 4 KB page)
    wire [10:0] page_words = 11'd1024 - {1'b0, x_cur[11:2]};
    wire [4:0]  lim16      = x_left > 5'd16 ? 5'd16 : x_left;
`ifdef MUT_NO_4K_SPLIT
    wire [4:0]  next_beats = lim16;
`else
    wire [4:0]  next_beats = page_words < {6'b0, lim16} ? page_words[4:0] : lim16;
`endif

    assign m_arvalid = xst == X_AR;
    assign m_araddr  = x_cur;
    assign m_arlen   = {3'b0, next_beats - 5'd1};
    assign m_rready  = xst == X_R;
    assign m_awvalid = xst == X_AW;
    assign m_awaddr  = x_cur;
    assign m_awlen   = {3'b0, next_beats - 5'd1};
    assign m_wvalid  = xst == X_W;
    assign m_wdata   = x_from_wb ? x_wb_word : ybuf[x_idx[2:0]];
    assign m_wlast   = x_beat + 5'd1 == x_beats;
    assign m_bready  = xst == X_B;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            xst    <= X_IDLE;
            x_done <= 1'b0;
            x_err  <= 1'b0;
        end else begin
            x_done <= 1'b0;
            case (xst)
                X_IDLE: if (x_go) begin
                    x_cur  <= x_addr0;
                    x_left <= x_n;
                    x_idx  <= 5'd0;
                    x_err  <= 1'b0;
                    xst    <= x_write ? X_AW : X_AR;
                end
                X_AR: if (m_arready) begin
                    x_beats     <= next_beats;
                    x_left      <= x_left - next_beats;
                    x_burst_err <= 1'b0;
                    xst         <= X_R;
                end
                X_AW: if (m_awready) begin
                    x_beats <= next_beats;
                    x_left  <= x_left - next_beats;
                    x_beat  <= 5'd0;
                    xst     <= X_W;
                end
                X_R: if (m_rvalid) begin
                    if (x_to_vbuf) vbuf[x_idx[0]] <= m_rdata;
                    else           rbuf[x_idx[3:0]] <= m_rdata;
                    x_idx <= x_idx + 5'd1;
                    if (m_rresp[1]) x_burst_err <= 1'b1;
                    if (m_rlast) begin
                        if (m_rresp[1] || x_burst_err) begin
                            x_err      <= 1'b1;
                            x_err_addr <= x_cur;
                            x_done     <= 1'b1;
                            xst        <= X_IDLE;
                        end else if (x_left == 5'd0) begin
                            x_done <= 1'b1;
                            xst    <= X_IDLE;
                        end else begin
                            x_cur <= x_cur + {25'b0, x_beats, 2'b0};
                            xst   <= X_AR;
                        end
                    end
                end
                X_W: if (m_wready) begin
                    x_idx  <= x_idx + 5'd1;
                    x_beat <= x_beat + 5'd1;
                    if (m_wlast) xst <= X_B;
                end
                X_B: if (m_bvalid) begin
                    if (m_bresp[1]) begin
                        x_err      <= 1'b1;
                        x_err_addr <= x_cur;
                        x_done     <= 1'b1;
                        xst        <= X_IDLE;
                    end else if (x_left == 5'd0) begin
                        x_done <= 1'b1;
                        xst    <= X_IDLE;
                    end else begin
                        x_cur <= x_cur + {25'b0, x_beats, 2'b0};
                        xst   <= X_AW;
                    end
                end
                default: xst <= X_IDLE;
            endcase
        end
    end

    // ---- dot product of one row (8 lanes, masked by cols) ------------------------------
    function automatic logic signed [31:0] dot(input logic [31:0] r0, input logic [31:0] r1,
                                               input logic [31:0] v0, input logic [31:0] v1,
                                               input logic [3:0] ncols);
        logic [63:0] rb, vb;
        logic signed [31:0] acc, a, b;
        integer c;
        rb = {r1, r0};
        vb = {v1, v0};
        acc = 32'sd0;
        for (c = 0; c < 8; c = c + 1) begin
            a = {{24{rb[8*c+7]}}, rb[8*c +: 8]};
`ifdef MVU_PLANTED_BUG
            b = {24'b0, vb[8*c +: 8]};  // negative control: vector read as unsigned
`else
            b = {{24{vb[8*c+7]}}, vb[8*c +: 8]};
`endif
            if (c < {28'b0, ncols}) acc = acc + a * b;
        end
        dot = acc;
    endfunction

    // ---- sequencer --------------------------------------------------------------------
    wire dims_ok = rows >= 4'd1 && rows <= 4'd8 && cols >= 4'd1 && cols <= 4'd8;
    // first misaligned operand (MAT, VEC, DST in this order), for ERR_ADDR
    wire        mis_any  = d_mat[1:0] != 2'b0 || d_vec[1:0] != 2'b0 || d_dst[1:0] != 2'b0;
    wire [31:0] mis_addr = d_mat[1:0] != 2'b0 ? d_mat : (d_vec[1:0] != 2'b0 ? d_vec : d_dst);
`ifdef MUT_ERRADDR_DESC
    wire [31:0] bus_err_addr = d_ptr;       // planted bug: descriptor instead of the burst
`else
    wire [31:0] bus_err_addr = x_err_addr;
`endif
`ifdef MUT_OWN_IGNORED
    wire owned = 1'b1;                      // planted bug: OWN bit not checked
`else
    wire owned = d_ctl[31];
`endif

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state         <= IDLE;
            desc_addr_reg <= '0;
            irq_en        <= '0;
            err_code      <= E_NONE;
            err_addr      <= '0;
            done_count    <= '0;
            cycles        <= '0;
            st_done       <= 1'b0;
            st_err        <= 1'b0;
            st_aborted    <= 1'b0;
            abort_req     <= 1'b0;
            x_go          <= 1'b0;
        end else begin
            x_go <= 1'b0;

            // register writes
            if (wr && s_addr == A_IRQ_EN) irq_en <= {28'b0, s_wdata[3:1], 1'b0};
            if (wr && s_addr == A_DESC)   desc_addr_reg <= s_wdata;
            if (status_w1c) begin
`ifdef MUT_W1C_CLEARS_ALL
                st_done    <= 1'b0;         // planted bug: any write clears everything
                st_err     <= 1'b0;
                st_aborted <= 1'b0;
`else
                if (s_wdata[1]) st_done    <= 1'b0;
                if (s_wdata[2]) st_err     <= 1'b0;
                if (s_wdata[3]) st_aborted <= 1'b0;
`endif
            end
`ifndef MUT_ABORT_IGNORED
            if (abort_wr) abort_req <= 1'b1;
`endif
            if (busy) cycles <= cycles + 32'd1;

            case (state)
                IDLE: if (start) begin
                    st_done    <= 1'b0;
                    st_err     <= 1'b0;
                    st_aborted <= 1'b0;
                    abort_req  <= 1'b0;
                    err_code   <= E_NONE;
                    err_addr   <= '0;
                    done_count <= '0;
                    cycles     <= '0;
                    d_ptr      <= desc_addr_reg;
                    state      <= D_CHECK;
                end
                D_CHECK: begin
                    if (abort_req) begin
                        abort_req  <= 1'b0;
                        st_aborted <= 1'b1;
                        state      <= IDLE;
                    end else if (d_ptr[1:0] != 2'b0) begin
                        err_code <= E_MISALIGNED;
                        err_addr <= d_ptr;
                        st_err   <= 1'b1;
                        state    <= IDLE;
                    end else begin
                        x_addr0 <= d_ptr; x_n <= 5'd5; x_write <= 1'b0; x_to_vbuf <= 1'b0;
                        x_go    <= 1'b1;
                        state   <= D_READ;
                    end
                end
                D_READ: if (x_done) begin
                    if (x_err) begin
                        err_code <= E_BUS;
                        err_addr <= x_err_addr;
                        st_err   <= 1'b1;
                        state    <= IDLE;
                    end else begin
                        d_ctl  <= rbuf[0];
                        d_mat  <= rbuf[1];
                        d_vec  <= rbuf[2];
                        d_dst  <= rbuf[3];
                        d_next <= rbuf[4];
                        state  <= D_EVAL;
                    end
                end
                D_EVAL: begin
                    if (!owned) begin
                        err_code <= E_NOT_OWNED;
                        err_addr <= d_ptr;
                        st_err   <= 1'b1;
                        state    <= IDLE;
                    end else if (!dims_ok || mis_any) begin
                        err_code  <= dims_ok ? E_MISALIGNED : E_BAD_DIM;
                        err_addr  <= dims_ok ? mis_addr : d_ptr;
                        pend_fail <= 1'b1;
                        x_addr0   <= d_ptr; x_n <= 5'd1; x_write <= 1'b1; x_from_wb <= 1'b1;
                        x_wb_word <= (d_ctl & 32'h0000_0F0F)
                                     | {5'b0, (dims_ok ? E_MISALIGNED : E_BAD_DIM), 24'b0};
                        x_go      <= 1'b1;
                        state     <= WB_WRITE;
                    end else begin
                        x_addr0 <= d_mat; x_n <= {rows, 1'b0}; x_write <= 1'b0; x_to_vbuf <= 1'b0;
                        x_go    <= 1'b1;
                        state   <= M_READ;
                    end
                end
                M_READ, V_READ: if (x_done) begin
                    if (x_err) begin
                        err_code  <= E_BUS;
                        err_addr  <= bus_err_addr;
                        pend_fail <= 1'b1;
                        x_addr0   <= d_ptr; x_n <= 5'd1; x_write <= 1'b1; x_from_wb <= 1'b1;
                        x_wb_word <= (d_ctl & 32'h0000_0F0F) | {5'b0, E_BUS, 24'b0};
                        x_go      <= 1'b1;
                        state     <= WB_WRITE;
                    end else if (state == M_READ) begin
                        x_addr0 <= d_vec; x_n <= 5'd2; x_write <= 1'b0; x_to_vbuf <= 1'b1;
                        x_go    <= 1'b1;
                        state   <= V_READ;
                    end else begin
                        row   <= 4'd0;
                        state <= COMPUTE;
                    end
                end
                COMPUTE: begin
                    ybuf[row[2:0]] <= dot(rbuf[{row[2:0], 1'b0}], rbuf[{row[2:0], 1'b1}],
                                          vbuf[0], vbuf[1], cols);
                    row <= row + 4'd1;
                    if (row + 4'd1 == rows) begin
                        x_addr0 <= d_dst; x_n <= {1'b0, rows}; x_write <= 1'b1; x_from_wb <= 1'b0;
                        x_go    <= 1'b1;
                        state   <= Y_WRITE;
                    end
                end
                Y_WRITE: if (x_done) begin
                    pend_fail <= x_err;
                    if (x_err) begin
                        err_code <= E_BUS;
                        err_addr <= bus_err_addr;
                    end
                    x_addr0   <= d_ptr; x_n <= 5'd1; x_write <= 1'b1; x_from_wb <= 1'b1;
                    x_wb_word <= (d_ctl & 32'h0000_0F0F) | {5'b0, (x_err ? E_BUS : E_NONE), 24'b0};
                    x_go      <= 1'b1;
                    state     <= WB_WRITE;
                end
                WB_WRITE: if (x_done) begin
                    if (x_err && !pend_fail) begin
                        // the write-back itself failed (D was just read, so not reachable
                        // with the SoC's window; kept equal to the SystemC model)
                        st_err   <= 1'b1;
                        err_code <= E_BUS;
                        err_addr <= x_err_addr;
                        state    <= IDLE;
                    end else if (pend_fail) begin
                        st_err <= 1'b1;
                        state  <= IDLE;
                    end else begin
                        done_count <= done_count + 32'd1;
                        state      <= FINISH;
                    end
                end
                FINISH: begin
                    if (d_next == 32'b0) begin
                        st_done <= 1'b1;
                        state   <= IDLE;
                    end else begin
                        d_ptr <= d_next;
                        state <= D_CHECK;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    // ---- assertions ------------------------------------------------------------------
    // Requests stay stable until accepted (AXI rule).
    a_ar_stable: assert property (@(posedge clk) disable iff (!rst_n)
        m_arvalid && !m_arready |=> m_arvalid && $stable(m_araddr) && $stable(m_arlen));
    a_aw_stable: assert property (@(posedge clk) disable iff (!rst_n)
        m_awvalid && !m_awready |=> m_awvalid && $stable(m_awaddr) && $stable(m_awlen));
    a_w_stable: assert property (@(posedge clk) disable iff (!rst_n)
        m_wvalid && !m_wready |=> m_wvalid && $stable(m_wdata) && $stable(m_wlast));
    // At most 16 beats, never across a 4 KB boundary, word aligned.
    a_ar_page: assert property (@(posedge clk) disable iff (!rst_n)
        m_arvalid |-> m_arlen < 8'd16 && m_araddr[1:0] == 2'b0
                      && {1'b0, m_araddr[11:0]} + {3'b0, m_arlen, 2'b0} + 13'd4 <= 13'd4096);
    a_aw_page: assert property (@(posedge clk) disable iff (!rst_n)
        m_awvalid |-> m_awlen < 8'd16 && m_awaddr[1:0] == 2'b0
                      && {1'b0, m_awaddr[11:0]} + {3'b0, m_awlen, 2'b0} + 13'd4 <= 13'd4096);
    // No bus traffic while idle; one transaction at a time.
    a_idle_quiet: assert property (@(posedge clk) disable iff (!rst_n)
        !busy |-> !m_arvalid && !m_awvalid && !m_wvalid);
    // One transaction in flight: no new request while a read or write response is open.
    logic sva_rd_open, sva_wr_open;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            sva_rd_open <= 1'b0;
            sva_wr_open <= 1'b0;
        end else begin
            if (m_arvalid && m_arready) sva_rd_open <= 1'b1;
            else if (m_rvalid && m_rready && m_rlast) sva_rd_open <= 1'b0;
            if (m_awvalid && m_awready) sva_wr_open <= 1'b1;
            else if (m_bvalid && m_bready) sva_wr_open <= 1'b0;
        end
    end
    a_one_txn: assert property (@(posedge clk) disable iff (!rst_n)
        (m_arvalid || m_awvalid) |-> !sva_rd_open && !sva_wr_open && !(m_arvalid && m_awvalid));
    // Write-1-to-clear: writing all three end bits while idle clears the interrupt.
    a_irq_w1c: assert property (@(posedge clk) disable iff (!rst_n)
        wr && s_addr == A_STATUS && s_wdata[3:1] == 3'b111 && !busy |=> !irq);
    // An interrupt is raised only by the end of a run or by a write to IRQ_EN.
    a_irq_source: assert property (@(posedge clk) disable iff (!rst_n)
        $rose(irq) |-> $past(busy) || $past(wr && s_addr == A_IRQ_EN));
    // At most one of DONE / ERR / ABORTED after a run.
    a_one_end: assert property (@(posedge clk) disable iff (!rst_n)
        $onehot0({st_done, st_err, st_aborted}));

    // ---- cover points: the interesting cases are really reached -------------------------
    c_page_split: cover property (@(posedge clk) disable iff (!rst_n)
        m_arvalid && m_arready && m_araddr[11:0] == 12'h000 && x_cur != x_addr0);
    c_read_error: cover property (@(posedge clk) disable iff (!rst_n) m_rvalid && m_rresp[1]);
    c_write_error: cover property (@(posedge clk) disable iff (!rst_n) m_bvalid && m_bresp[1]);
    c_abort: cover property (@(posedge clk) disable iff (!rst_n) $rose(st_aborted));
    c_irq: cover property (@(posedge clk) disable iff (!rst_n) $rose(irq));
`endif
endmodule
