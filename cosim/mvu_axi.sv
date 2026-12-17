// AXI shell around rtl/mvu.sv for co-simulation with Renode (Verilator).
//
// s_axil_*: AXI4-Lite subordinate for the registers (Renode drives it).
// m_axi_*:  AXI4 manager for the MVU's DMA, single 32-bit beats, INCR, len 0
//           (Renode answers it from its system bus).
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
    output logic        m_axi_rready
);
    wire rst_n = !reset;

    // ---- MVU core ---------------------------------------------------------------
    logic        s_valid, s_ready;
    logic [7:0]  s_addr;
    logic [31:0] s_wdata, s_rdata;
    logic [3:0]  s_wstrb;
    logic        m_valid, m_ready;
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic [3:0]  m_wstrb;

    mvu u_mvu (
        .clk(clock), .rst_n,
        .s_valid, .s_addr, .s_wdata, .s_wstrb, .s_ready, .s_rdata,
        .m_valid, .m_addr, .m_wdata, .m_wstrb, .m_ready, .m_rdata
    );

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

    // ---- MVU DMA port -> AXI4 manager, one beat per request ----------------------
    typedef enum logic [2:0] {M_IDLE, M_AW, M_W, M_B, M_AR, M_R, M_ACK} mstate_t;
    mstate_t mst;
    logic [31:0] m_rdata_q;

    assign m_axi_awid    = 4'd0;
    assign m_axi_awaddr  = m_addr;
    assign m_axi_awlen   = 8'd0;
    assign m_axi_awsize  = 3'd2;   // 4 bytes
    assign m_axi_awburst = 2'b01;  // INCR
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awcache = 4'b0;
    assign m_axi_awprot  = 3'b0;
    assign m_axi_awqos   = 4'b0;
    assign m_axi_awvalid = mst == M_AW;
    assign m_axi_wdata   = m_wdata;
    assign m_axi_wstrb   = m_wstrb;
    assign m_axi_wlast   = 1'b1;
    assign m_axi_wvalid  = mst == M_W;
    assign m_axi_bready  = mst == M_B;
    assign m_axi_arid    = 4'd0;
    assign m_axi_araddr  = m_addr;
    assign m_axi_arlen   = 8'd0;
    assign m_axi_arsize  = 3'd2;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arcache = 4'b0;
    assign m_axi_arprot  = 3'b0;
    assign m_axi_arqos   = 4'b0;
    assign m_axi_arvalid = mst == M_AR;
    assign m_axi_rready  = mst == M_R;

    assign m_ready = mst == M_ACK;
    assign m_rdata = m_rdata_q;

    always_ff @(posedge clock) begin
        if (reset) begin
            mst       <= M_IDLE;
            m_rdata_q <= '0;
        end else begin
            unique case (mst)
                M_IDLE: if (m_valid) mst <= (m_wstrb != 4'b0) ? M_AW : M_AR;
                M_AW:   if (m_axi_awready) mst <= M_W;
                M_W:    if (m_axi_wready) mst <= M_B;
                M_B:    if (m_axi_bvalid) mst <= M_ACK;
                M_AR:   if (m_axi_arready) mst <= M_R;
                M_R:    if (m_axi_rvalid) begin
                    m_rdata_q <= m_axi_rdata;
                    mst       <= M_ACK;
                end
                M_ACK:  mst <= M_IDLE;
                default: mst <= M_IDLE;
            endcase
        end
    end

    // Inputs that carry no information for this design.
    wire unused = &{1'b0, s_axil_awprot, s_axil_arprot, s_axil_awaddr[63:8], s_axil_araddr[63:8],
                    s_axil_wdata[63:32], s_axil_wstrb[7:4], m_axi_bid, m_axi_bresp, m_axi_rid,
                    m_axi_rresp, m_axi_rlast};
endmodule
