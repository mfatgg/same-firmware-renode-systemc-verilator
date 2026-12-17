// AXI shell around rtl/mvu.sv for co-simulation with Renode (Verilator).
//
// s_axil_*: AXI4-Lite subordinate for the registers (Renode drives it).
// m_axi_*:  AXI4 manager for the MVU's DMA: INCR bursts of up to 16 32-bit beats,
//           never across 4 KB (Renode answers it from its system bus). axi_window
//           sits in between and answers DECERR at and above 0x10000, because Renode
//           reads unmapped addresses as 0 with a warning instead of a bus error.
// irq:      MVU interrupt, level; sim_main.cpp forwards changes to Renode (GPIO 0).
// Address and data of the AXI4-Lite side are 64 bits wide because Renode's
// integration library accesses them through 64-bit pointers; only the low bits
// are used. Reset is active high, as in Renode's verilated samples (INVERT_RESET).
module mvu_axi (
    input  logic        clock,
    input  logic        reset,
    // AXI4-Lite subordinate (registers)
    input  logic [63:0] s_axil_awaddr,
    input  logic [2:0]  s_axil_awprot,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [63:0] s_axil_wdata,
    input  logic [7:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [63:0] s_axil_araddr,
    input  logic [2:0]  s_axil_arprot,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [63:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready,
    // AXI4 manager (DMA)
    output logic [3:0]  m_axi_awid,
    output logic [31:0] m_axi_awaddr,
    output logic [7:0]  m_axi_awlen,
    output logic [2:0]  m_axi_awsize,
    output logic [1:0]  m_axi_awburst,
    output logic        m_axi_awlock,
    output logic [3:0]  m_axi_awcache,
    output logic [2:0]  m_axi_awprot,
    output logic [3:0]  m_axi_awqos,
    output logic        m_axi_awvalid,
    input  logic        m_axi_awready,
    output logic [31:0] m_axi_wdata,
    output logic [3:0]  m_axi_wstrb,
    output logic        m_axi_wlast,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,
    input  logic [3:0]  m_axi_bid,
    input  logic [1:0]  m_axi_bresp,
    input  logic        m_axi_bvalid,
    output logic        m_axi_bready,
    output logic [3:0]  m_axi_arid,
    output logic [31:0] m_axi_araddr,
    output logic [7:0]  m_axi_arlen,
    output logic [2:0]  m_axi_arsize,
    output logic [1:0]  m_axi_arburst,
    output logic        m_axi_arlock,
    output logic [3:0]  m_axi_arcache,
    output logic [2:0]  m_axi_arprot,
    output logic [3:0]  m_axi_arqos,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [3:0]  m_axi_rid,
    input  logic [31:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rlast,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready,
    output logic        irq
);
    wire rst_n = !reset;

    // ---- MVU core and DMA window -----------------------------------------------
    logic        s_valid, s_ready;
    logic [7:0]  s_addr;
    logic [31:0] s_wdata, s_rdata;
    logic [3:0]  s_wstrb;
    logic a_arvalid, a_arready, a_rvalid, a_rready, a_rlast, a_awvalid, a_awready;
    logic a_wvalid, a_wready, a_wlast, a_bvalid, a_bready;
    logic [31:0] a_araddr, a_rdata, a_awaddr, a_wdata;
    logic [7:0]  a_arlen, a_awlen;
    logic [1:0]  a_rresp, a_bresp;

    mvu u_mvu (
        .clk(clock), .rst_n,
        .s_valid, .s_addr, .s_wdata, .s_wstrb, .s_ready, .s_rdata, .irq,
        .m_arvalid(a_arvalid), .m_arready(a_arready), .m_araddr(a_araddr), .m_arlen(a_arlen),
        .m_rvalid(a_rvalid), .m_rready(a_rready), .m_rdata(a_rdata), .m_rresp(a_rresp),
        .m_rlast(a_rlast), .m_awvalid(a_awvalid), .m_awready(a_awready), .m_awaddr(a_awaddr),
        .m_awlen(a_awlen), .m_wvalid(a_wvalid), .m_wready(a_wready), .m_wdata(a_wdata),
        .m_wlast(a_wlast), .m_bvalid(a_bvalid), .m_bready(a_bready), .m_bresp(a_bresp)
    );

    axi_window #(.LIMIT(32'h0001_0000), .STALL(0)) u_win (
        .clk(clock), .rst_n,
        .m_arvalid(a_arvalid), .m_arready(a_arready), .m_araddr(a_araddr), .m_arlen(a_arlen),
        .m_rvalid(a_rvalid), .m_rready(a_rready), .m_rdata(a_rdata), .m_rresp(a_rresp),
        .m_rlast(a_rlast), .m_awvalid(a_awvalid), .m_awready(a_awready), .m_awaddr(a_awaddr),
        .m_awlen(a_awlen), .m_wvalid(a_wvalid), .m_wready(a_wready), .m_wdata(a_wdata),
        .m_wlast(a_wlast), .m_bvalid(a_bvalid), .m_bready(a_bready), .m_bresp(a_bresp),
        .s_arvalid(m_axi_arvalid), .s_arready(m_axi_arready), .s_araddr(m_axi_araddr),
        .s_arlen(m_axi_arlen), .s_rvalid(m_axi_rvalid), .s_rready(m_axi_rready),
        .s_rdata(m_axi_rdata), .s_rresp(m_axi_rresp), .s_rlast(m_axi_rlast),
        .s_awvalid(m_axi_awvalid), .s_awready(m_axi_awready), .s_awaddr(m_axi_awaddr),
        .s_awlen(m_axi_awlen), .s_wvalid(m_axi_wvalid), .s_wready(m_axi_wready),
        .s_wdata(m_axi_wdata), .s_wlast(m_axi_wlast), .s_bvalid(m_axi_bvalid),
        .s_bready(m_axi_bready), .s_bresp(m_axi_bresp)
    );

    // fixed AXI4 attributes: ID 0, 4-byte beats, INCR, normal access
    assign m_axi_awid = '0;  assign m_axi_arid = '0;
    assign m_axi_awsize = 3'd2;  assign m_axi_arsize = 3'd2;
    assign m_axi_awburst = 2'b01;  assign m_axi_arburst = 2'b01;
    assign m_axi_awlock = 1'b0;  assign m_axi_arlock = 1'b0;
    assign m_axi_awcache = 4'b0011;  assign m_axi_arcache = 4'b0011;
    assign m_axi_awprot = 3'b000;  assign m_axi_arprot = 3'b000;
    assign m_axi_awqos = 4'b0;  assign m_axi_arqos = 4'b0;
    assign m_axi_wstrb = 4'hF;

    // ---- AXI4-Lite subordinate -> MVU register port ------------------------------
    typedef enum logic [2:0] {S_IDLE, S_W, S_B, S_R} sstate_t;
    sstate_t sst;
    logic [7:0]  s_addr_q;
    logic [31:0] rdata_q;

    assign s_axil_awready = sst == S_IDLE;
    assign s_axil_arready = sst == S_IDLE && !s_axil_awvalid;
    assign s_axil_wready  = sst == S_W;
    assign s_axil_bvalid  = sst == S_B;
    assign s_axil_bresp   = 2'b00;
    assign s_axil_rvalid  = sst == S_R;
    assign s_axil_rresp   = 2'b00;
    assign s_axil_rdata   = {32'b0, rdata_q};

    // One register access per AXI transfer: a write in the W beat, a read in the AR beat.
    wire w_beat  = sst == S_W && s_axil_wvalid;
    wire ar_beat = sst == S_IDLE && s_axil_arvalid && !s_axil_awvalid;
    assign s_valid = w_beat || ar_beat;
    assign s_addr  = w_beat ? s_addr_q : s_axil_araddr[7:0];
    assign s_wdata = s_axil_wdata[31:0];
    assign s_wstrb = w_beat ? s_axil_wstrb[3:0] : 4'b0;

    always_ff @(posedge clock) begin
        if (reset) begin
            sst      <= S_IDLE;
            s_addr_q <= '0;
            rdata_q  <= '0;
        end else begin
            unique case (sst)
                S_IDLE: if (s_axil_awvalid) begin
                    s_addr_q <= s_axil_awaddr[7:0];
                    sst      <= S_W;
                end else if (s_axil_arvalid) begin
                    rdata_q <= s_rdata;
                    sst     <= S_R;
                end
                S_W: if (s_axil_wvalid) sst <= S_B;
                S_B: if (s_axil_bready) sst <= S_IDLE;
                S_R: if (s_axil_rready) sst <= S_IDLE;
                default: sst <= S_IDLE;
            endcase
        end
    end

endmodule
