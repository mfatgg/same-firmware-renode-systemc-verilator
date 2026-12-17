// AXI4 subordinate (subset used by the MVU: INCR, 32-bit beats, one burst at a time)
// on a simple word port (valid/ready, as PicoRV32 memory): one word request per beat.
// Always answers OKAY; out-of-range addresses are rejected before, in axi_window.
module axi_sram (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        arvalid, output logic arready,
    input  logic [31:0] araddr,  input  logic [7:0] arlen,
    output logic        rvalid,  input  logic rready,
    output logic [31:0] rdata,   output logic [1:0] rresp, output logic rlast,
    input  logic        awvalid, output logic awready,
    input  logic [31:0] awaddr,  input  logic [7:0] awlen,
    input  logic        wvalid,  output logic wready,
    input  logic [31:0] wdata,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic        wlast,   // the beat count from AWLEN decides; WLAST only checked
    /* verilator lint_on UNUSEDSIGNAL */
    output logic        bvalid,  input  logic bready,
    output logic [1:0]  bresp,
    // word port
    output logic        mem_valid,
    output logic [31:0] mem_addr,
    output logic [31:0] mem_wdata,
    output logic [3:0]  mem_wstrb,
    input  logic        mem_ready,
    input  logic [31:0] mem_rdata
);
    typedef enum logic [2:0] {IDLE, RD_REQ, RD_BEAT, WR_WAIT, WR_REQ, WR_RESP} state_t;
    state_t state;
    logic [31:0] addr, wd;
    logic [7:0]  left;

    assign arready = state == IDLE;
    assign awready = state == IDLE && !arvalid;
    assign rvalid  = state == RD_BEAT;
    assign rresp   = 2'b00;
    assign rlast   = left == 8'd0;
    assign wready  = state == WR_WAIT;
    assign bvalid  = state == WR_RESP;
    assign bresp   = 2'b00;

    assign mem_valid = state == RD_REQ || state == WR_REQ;
    assign mem_addr  = addr;
    assign mem_wdata = wd;
    assign mem_wstrb = state == WR_REQ ? 4'hF : 4'h0;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state <= IDLE;
        end else begin
            case (state)
                IDLE: if (arvalid) begin
                    addr <= araddr; left <= arlen; state <= RD_REQ;
                end else if (awvalid) begin
                    addr <= awaddr; left <= awlen; state <= WR_WAIT;
                end
                RD_REQ: if (mem_ready) begin rdata <= mem_rdata; state <= RD_BEAT; end
                RD_BEAT: if (rready) begin
                    if (left == 8'd0) state <= IDLE;
                    else begin left <= left - 8'd1; addr <= addr + 32'd4; state <= RD_REQ; end
                end
                WR_WAIT: if (wvalid) begin wd <= wdata; state <= WR_REQ; end
                WR_REQ: if (mem_ready) begin
                    if (left == 8'd0) state <= WR_RESP;
                    else begin left <= left - 8'd1; addr <= addr + 32'd4; state <= WR_WAIT; end
                end
                WR_RESP: if (bready) state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    // WLAST comes exactly with the last beat announced by AWLEN.
    a_wlast: assert property (@(posedge clk) disable iff (!rst_n)
        state == WR_WAIT && wvalid |-> wlast == (left == 8'd0));
`endif
endmodule
