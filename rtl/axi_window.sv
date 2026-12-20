// Interconnect between the MVU's AXI4 manager port and the memory side.
//
// 1. Decode: a burst whose start address is at or above LIMIT is answered with DECERR
//    (every beat of a read, one B for a write) and never reaches the subordinate.
//    The manager never crosses 4 KB and LIMIT is a multiple of 4 KB, so the start
//    address decides for the whole burst.
// 2. Back-pressure: every channel goes through a one-entry register slice. With
//    STALL = 1 each slice also refuses to take data on pseudo-random cycles (16-bit
//    LFSR), so the manager sees random READY stalls and the subordinate random VALID
//    gaps. The slices keep the AXI rule that VALID, once raised, stays until READY.
// 3. Ordering: there are no IDs, so every response must come back in request order.
//    A DECERR is produced here and the good responses come from the subordinate, so an
//    error burst is decoded only when no forwarded burst of the same direction is still
//    open (rd_out / wr_out count them) and no earlier error B is waiting. Good bursts
//    behind an error wait until its responses are out (rerr_active, berr_pending).
//    Several bursts may be outstanding; tb/tb_window.sv checks the order with stalls.
// W beats are forwarded only after their AW has been decoded.
module axi_window #(
    parameter logic [31:0] LIMIT = 32'h0001_0000,
    parameter int          STALL = 0,
    parameter logic [15:0] SEED  = 16'hACE1
) (
    input  logic        clk,
    input  logic        rst_n,
    // from the manager
    input  logic        m_arvalid, output logic m_arready,
    input  logic [31:0] m_araddr,  input  logic [7:0] m_arlen,
    output logic        m_rvalid,  input  logic m_rready,
    output logic [31:0] m_rdata,   output logic [1:0] m_rresp, output logic m_rlast,
    input  logic        m_awvalid, output logic m_awready,
    input  logic [31:0] m_awaddr,  input  logic [7:0] m_awlen,
    input  logic        m_wvalid,  output logic m_wready,
    input  logic [31:0] m_wdata,   input  logic m_wlast,
    output logic        m_bvalid,  input  logic m_bready,
    output logic [1:0]  m_bresp,
    // to the subordinate
    output logic        s_arvalid, input  logic s_arready,
    output logic [31:0] s_araddr,  output logic [7:0] s_arlen,
    input  logic        s_rvalid,  output logic s_rready,
    input  logic [31:0] s_rdata,   input  logic [1:0] s_rresp, input logic s_rlast,
    output logic        s_awvalid, input  logic s_awready,
    output logic [31:0] s_awaddr,  output logic [7:0] s_awlen,
    output logic        s_wvalid,  input  logic s_wready,
    output logic [31:0] s_wdata,   output logic s_wlast,
    input  logic        s_bvalid,  output logic s_bready,
    input  logic [1:0]  s_bresp
);
    localparam logic [1:0] DECERR = 2'b11;

    // ---- pseudo-random "go" per channel ---------------------------------------------
    logic [15:0] lfsr;
    always_ff @(posedge clk) begin
        if (!rst_n) lfsr <= SEED;
        else        lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
    end
    // about 75 % go per channel when stalling
    wire go_ar = STALL == 0 || (lfsr[0]  | lfsr[1]);
    wire go_aw = STALL == 0 || (lfsr[3]  | lfsr[4]);
    wire go_w  = STALL == 0 || (lfsr[6]  | lfsr[7]);
    wire go_r  = STALL == 0 || (lfsr[9]  | lfsr[10]);
    wire go_b  = STALL == 0 || (lfsr[12] | lfsr[13]);

    // ---- one-entry slices -----------------------------------------------------------------
    logic        ar_full, aw_full, w_full, r_full, b_full;
    logic [39:0] ar_q, aw_q;
    logic [32:0] w_q;
    logic [34:0] r_q;
    logic [1:0]  b_q;

    // decoded (after-slice) request side
    wire         d_arvalid = ar_full;
    wire [31:0]  d_araddr  = ar_q[39:8];
    wire [7:0]   d_arlen   = ar_q[7:0];
    wire         d_awvalid = aw_full;
    wire [31:0]  d_awaddr  = aw_q[39:8];
    wire [7:0]   d_awlen   = aw_q[7:0];
    logic        d_arready, d_awready, d_wready;

    // response side into the R and B slices
    logic        rin_valid, bin_valid;
    logic [34:0] rin_data;
    logic [1:0]  bin_data;

    assign m_arready = !ar_full && go_ar;
    assign m_awready = !aw_full && go_aw;
    assign m_wready  = !w_full && go_w;
    wire   r_in_ready = !r_full && go_r;
    wire   b_in_ready = !b_full && go_b;

    assign m_rvalid = r_full;
    assign {m_rdata, m_rresp, m_rlast} = r_q;
    assign m_bvalid = b_full;
    assign m_bresp  = b_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ar_full <= 1'b0; aw_full <= 1'b0; w_full <= 1'b0; r_full <= 1'b0; b_full <= 1'b0;
        end else begin
            if (m_arvalid && m_arready) begin ar_full <= 1'b1; ar_q <= {m_araddr, m_arlen}; end
            else if (d_arvalid && d_arready) ar_full <= 1'b0;
            if (m_awvalid && m_awready) begin aw_full <= 1'b1; aw_q <= {m_awaddr, m_awlen}; end
            else if (d_awvalid && d_awready) aw_full <= 1'b0;
            if (m_wvalid && m_wready) begin w_full <= 1'b1; w_q <= {m_wdata, m_wlast}; end
            else if (w_full && d_wready) w_full <= 1'b0;
            if (rin_valid && r_in_ready) begin r_full <= 1'b1; r_q <= rin_data; end
            else if (m_rvalid && m_rready) r_full <= 1'b0;
            if (bin_valid && b_in_ready) begin b_full <= 1'b1; b_q <= bin_data; end
            else if (m_bvalid && m_bready) b_full <= 1'b0;
        end
    end

    // ---- decoder ----------------------------------------------------------------------
    logic       rerr_active, werr_active, berr_pending, w_open;
    logic [7:0] rerr_left;

    wire ar_bad = d_araddr >= LIMIT;
    wire aw_bad = d_awaddr >= LIMIT;

    // forwarded bursts whose last response has not yet come back from the subordinate
    logic [3:0] rd_out, wr_out;
    wire s_ar_hs = s_arvalid && s_arready;
    wire s_r_end = s_rvalid && s_rready && s_rlast;
    wire s_aw_hs = s_awvalid && s_awready;
    wire s_b_hs  = s_bvalid && s_bready;
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            rd_out <= '0;
            wr_out <= '0;
        end else begin
            rd_out <= rd_out + {3'b0, s_ar_hs} - {3'b0, s_r_end};
            wr_out <= wr_out + {3'b0, s_aw_hs} - {3'b0, s_b_hs};
        end
    end

    // read address
    assign s_arvalid = d_arvalid && !ar_bad && !rerr_active && rd_out != 4'hF;
    assign s_araddr  = d_araddr;
    assign s_arlen   = d_arlen;
    assign d_arready = ar_bad ? (!rerr_active && rd_out == 0) : (s_arready && s_arvalid);

    // read data: error generator or subordinate
    assign rin_valid = rerr_active ? 1'b1 : s_rvalid;
    assign rin_data  = rerr_active ? {32'b0, DECERR, rerr_left == 8'd0} : {s_rdata, s_rresp, s_rlast};
    assign s_rready  = !rerr_active && r_in_ready;

    // write address
    assign s_awvalid = d_awvalid && !aw_bad && !w_open && !berr_pending && wr_out != 4'hF;
    assign s_awaddr  = d_awaddr;
    assign s_awlen   = d_awlen;
    assign d_awready = aw_bad ? (!w_open && !berr_pending && wr_out == 0) : (s_awready && s_awvalid);

    // write data: only after the AW of the burst was decoded
    assign s_wvalid = w_full && w_open && !werr_active;
    assign {s_wdata, s_wlast} = w_q;
    assign d_wready = w_open && (werr_active ? 1'b1 : s_wready);

    // write response
    assign bin_valid = berr_pending ? 1'b1 : s_bvalid;
    assign bin_data  = berr_pending ? DECERR : s_bresp;
    assign s_bready  = !berr_pending && b_in_ready;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            rerr_active  <= 1'b0;
            werr_active  <= 1'b0;
            berr_pending <= 1'b0;
            w_open       <= 1'b0;
            rerr_left    <= '0;
        end else begin
            if (d_arvalid && d_arready && ar_bad) begin
                rerr_active <= 1'b1;
                rerr_left   <= d_arlen;
            end else if (rerr_active && r_in_ready) begin
                if (rerr_left == 8'd0) rerr_active <= 1'b0;
                else                   rerr_left   <= rerr_left - 8'd1;
            end
            if (d_awvalid && d_awready) begin
                w_open      <= 1'b1;
                werr_active <= aw_bad;
            end else if (w_full && d_wready && w_q[0]) begin
                w_open <= 1'b0;
                if (werr_active) berr_pending <= 1'b1;
                werr_active <= 1'b0;
            end
            if (berr_pending && b_in_ready) berr_pending <= 1'b0;
        end
    end
endmodule
