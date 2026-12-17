// MVU: int8 matrix-vector unit with a DMA-style register interface (spec/mvu.md).
//
// Slave port:  register access, PicoRV32-native style (valid/ready), answered in
//              the same cycle.
// Master port: the unit's own memory reads and writes. Request held stable until
//              m_ready; m_rdata is valid in the m_ready cycle.
module mvu (
    input  logic        clk,
    input  logic        rst_n,
    // register slave port (offset only)
    input  logic        s_valid,
    input  logic [7:0]  s_addr,
    input  logic [31:0] s_wdata,
    input  logic [3:0]  s_wstrb,
    output logic        s_ready,
    output logic [31:0] s_rdata,
    // DMA master port
    output logic        m_valid,
    output logic [31:0] m_addr,
    output logic [31:0] m_wdata,
    output logic [3:0]  m_wstrb,
    input  logic        m_ready,
    input  logic [31:0] m_rdata
);
    localparam logic [31:0] ID = 32'h4D56_5501;
    localparam logic [7:0] A_ID = 8'h00, A_CTRL = 8'h04, A_STATUS = 8'h08, A_MAT = 8'h0C,
                           A_VEC = 8'h10, A_DST = 8'h14, A_DIM = 8'h18, A_CYCLES = 8'h1C;

    typedef enum logic [2:0] {IDLE, VEC0, VEC1, ROW0, ROW1, WRITE} state_t;
    state_t state;

    logic [31:0] mat_addr, vec_addr, dst_addr, cycles;
    logic [3:0]  rows, cols, row;
    logic        done, err;
    logic [31:0] vec_w[2];
    logic [31:0] row_w0;
    logic [31:0] result;

    wire busy = state != IDLE;

    // ---- register slave port ----------------------------------------------
    assign s_ready = s_valid;
    wire wr = s_valid && |s_wstrb;

    always_comb begin
        unique case (s_addr)
            A_ID:     s_rdata = ID;
            A_STATUS: s_rdata = {29'b0, err, done, busy};
            A_MAT:    s_rdata = mat_addr;
            A_VEC:    s_rdata = vec_addr;
            A_DST:    s_rdata = dst_addr;
            A_DIM:    s_rdata = {20'b0, cols, 4'b0, rows};
            A_CYCLES: s_rdata = cycles;
            default:  s_rdata = 32'b0;
        endcase
    end

    wire start = wr && s_addr == A_CTRL && s_wdata[0] && !busy;
    wire dims_ok = rows >= 4'd1 && rows <= 4'd8 && cols >= 4'd1 && cols <= 4'd8;
    wire aligned = ((mat_addr | vec_addr | dst_addr) & 32'h3) == 32'h0;

    // ---- dot product of one row (8 lanes, masked by cols) -------------------
    function automatic logic signed [31:0] dot(input logic [31:0] r0, input logic [31:0] r1,
                                               input logic [31:0] v0, input logic [31:0] v1,
                                               input logic [3:0] ncols);
        // Plain Verilog-2005 style on purpose (no casts, no "return", no "int"):
        // the same file must parse in Verilator, Yosys 0.33 (Ubuntu 24.04) and Yosys 0.70.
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

    // ---- DMA master ---------------------------------------------------------
    always_comb begin
        m_valid = 1'b0;
        m_addr  = 32'b0;
        m_wdata = 32'b0;
        m_wstrb = 4'b0;
        unique case (state)
            VEC0:  begin m_valid = 1'b1; m_addr = vec_addr; end
            VEC1:  begin m_valid = 1'b1; m_addr = vec_addr + 32'd4; end
            ROW0:  begin m_valid = 1'b1; m_addr = mat_addr + {25'b0, row, 3'b0}; end
            ROW1:  begin m_valid = 1'b1; m_addr = mat_addr + {25'b0, row, 3'b0} + 32'd4; end
            WRITE: begin
                m_valid = 1'b1;
                m_addr  = dst_addr + {26'b0, row, 2'b0};
                m_wdata = result;
                m_wstrb = 4'hF;
            end
            default: ;
        endcase
    end

    always_ff @(posedge clk) begin  // synchronous reset, like PicoRV32
        if (!rst_n) begin
            state    <= IDLE;
            mat_addr <= '0;
            vec_addr <= '0;
            dst_addr <= '0;
            rows     <= '0;
            cols     <= '0;
            row      <= '0;
            done     <= 1'b0;
            err      <= 1'b0;
            cycles   <= '0;
            vec_w[0] <= '0;
            vec_w[1] <= '0;
            row_w0   <= '0;
            result   <= '0;
        end else begin
            if (wr && !busy) begin
                unique case (s_addr)
                    A_MAT: mat_addr <= s_wdata;
                    A_VEC: vec_addr <= s_wdata;
                    A_DST: dst_addr <= s_wdata;
                    A_DIM: begin rows <= s_wdata[3:0]; cols <= s_wdata[11:8]; end
                    default: ;
                endcase
            end

            if (busy) cycles <= cycles + 32'd1;

            unique case (state)
                IDLE: if (start) begin
                    done   <= 1'b0;
                    err    <= 1'b0;
                    row    <= '0;
                    if (!dims_ok || !aligned) begin
                        done   <= 1'b1;
                        err    <= 1'b1;
                        cycles <= 32'd1;
                    end else begin
                        cycles <= 32'd0;
                        state  <= VEC0;
                    end
                end
                VEC0: if (m_ready) begin vec_w[0] <= m_rdata; state <= VEC1; end
                VEC1: if (m_ready) begin vec_w[1] <= m_rdata; state <= ROW0; end
                ROW0: if (m_ready) begin row_w0 <= m_rdata; state <= ROW1; end
                ROW1: if (m_ready) begin
                    result <= dot(row_w0, m_rdata, vec_w[0], vec_w[1], cols);
                    state  <= WRITE;
                end
                WRITE: if (m_ready) begin
                    if (row + 4'd1 == rows) begin
                        done  <= 1'b1;
                        state <= IDLE;
                    end else begin
                        row   <= row + 4'd1;
                        state <= ROW0;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    // ---- assertions ---------------------------------------------------------
    // A DMA request stays stable until it is accepted.
    a_req_stable: assert property (@(posedge clk) disable iff (!rst_n)
        m_valid && !m_ready |=> m_valid && $stable(m_addr) && $stable(m_wstrb) && $stable(m_wdata));
    // No bus traffic while idle.
    a_idle_quiet: assert property (@(posedge clk) disable iff (!rst_n) !busy |-> !m_valid);
    // DONE and BUSY are never set together.
    a_done_not_busy: assert property (@(posedge clk) disable iff (!rst_n) !(done && busy));
    // Error means no traffic: ERR is only raised from IDLE.
    a_err_from_idle: assert property (@(posedge clk) disable iff (!rst_n) $rose(err) |-> !busy);
`endif
endmodule
