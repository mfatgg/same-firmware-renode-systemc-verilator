// Unit bench for rtl/axi_window.sv in front of rtl/axi_sram.sv.
// A manager that keeps several bursts outstanding in both directions, a quarter of them
// to addresses at or above LIMIT, with random READY on the manager side and random
// memory latency. Checks: responses in request order, DECERR exactly for bad bursts,
// RLAST on the last beat, read data, the number of B responses, final memory.
// Reads use 0x000-0x7FF, writes 0x800-0xFFF, so read data never depends on write order.
module tb_window;
    localparam logic [31:0] LIMIT = 32'h1000;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        m_arvalid = 0, m_arready, m_rvalid, m_rready = 1, m_rlast;
    logic        m_awvalid = 0, m_awready, m_wvalid = 0, m_wready, m_wlast = 0, m_bvalid, m_bready = 1;
    logic [31:0] m_araddr = 0, m_rdata, m_awaddr = 0, m_wdata = 0;
    logic [7:0]  m_arlen = 0, m_awlen = 0;
    logic [1:0]  m_rresp, m_bresp;
    logic        s_arvalid, s_arready, s_rvalid, s_rready, s_rlast, s_awvalid, s_awready;
    logic        s_wvalid, s_wready, s_wlast, s_bvalid, s_bready;
    logic [31:0] s_araddr, s_rdata, s_awaddr, s_wdata;
    logic [7:0]  s_arlen, s_awlen;
    logic [1:0]  s_rresp, s_bresp;
    logic        mem_valid, mem_ready = 0;
    logic [31:0] mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  mem_wstrb;

    axi_window #(.LIMIT(LIMIT), .STALL(1), .SEED(16'h1D0F)) dut (.*);
    axi_sram sram (
        .clk, .rst_n,
        .arvalid(s_arvalid), .arready(s_arready), .araddr(s_araddr), .arlen(s_arlen),
        .rvalid(s_rvalid), .rready(s_rready), .rdata(s_rdata), .rresp(s_rresp), .rlast(s_rlast),
        .awvalid(s_awvalid), .awready(s_awready), .awaddr(s_awaddr), .awlen(s_awlen),
        .wvalid(s_wvalid), .wready(s_wready), .wdata(s_wdata), .wlast(s_wlast),
        .bvalid(s_bvalid), .bready(s_bready), .bresp(s_bresp),
        .mem_valid, .mem_addr, .mem_wdata, .mem_wstrb, .mem_ready, .mem_rdata);

    // memory with a random wait state
    logic [31:0] mem [1024];
    initial foreach (mem[i]) mem[i] = 32'hA000_0000 + i;
    always_ff @(posedge clk) begin
        mem_ready <= mem_valid && !mem_ready && ($urandom_range(0, 3) != 0);
        if (mem_valid && !mem_ready) begin
            mem_rdata <= mem[mem_addr[11:2]];
            if (mem_wstrb == 4'hF) mem[mem_addr[11:2]] <= mem_wdata;
        end
    end

    int errors = 0;
    task automatic fail(string msg);
        errors++;
        if (errors <= 10) $display("TB_WINDOW ERROR: %s", msg);
    endtask

    // ---- expected responses, in request order -------------------------------------
    typedef struct { bit bad; logic [31:0] addr; int len; } req_t;
    req_t rq[$], wq[$];
    logic [31:0] exp_mem [1024];
    initial foreach (exp_mem[i]) exp_mem[i] = 32'hA000_0000 + i;

    always @(posedge clk) begin
        if (m_arvalid && m_arready) rq.push_back('{m_araddr >= LIMIT, m_araddr, m_arlen});
        if (m_awvalid && m_awready) wq.push_back('{m_awaddr >= LIMIT, m_awaddr, m_awlen});
    end

    int r_beat = 0, n_r = 0, n_rerr = 0, n_b = 0, n_berr = 0, max_rd_out = 0, max_wr_out = 0;
    always @(posedge clk) begin
        if (m_rvalid && m_rready) begin
            if (rq.size() == 0) fail("R beat without a request");
            else begin
                automatic req_t r = rq[0];
                if (m_rresp != (r.bad ? 2'b11 : 2'b00))
                    fail($sformatf("R resp %0d for %s read at %h", m_rresp, r.bad ? "bad" : "good", r.addr));
                if (!r.bad && m_rdata != 32'hA000_0000 + r.addr[11:2] + r_beat)
                    fail($sformatf("R data %h at %h beat %0d", m_rdata, r.addr, r_beat));
                if (m_rlast != (r_beat == r.len))
                    fail($sformatf("RLAST=%0d on beat %0d of %0d", m_rlast, r_beat, r.len + 1));
                if (r_beat == r.len) begin
                    void'(rq.pop_front());
                    r_beat = 0; n_r++; if (r.bad) n_rerr++;
                end else r_beat++;
            end
        end
        if (m_bvalid && m_bready) begin
            if (wq.size() == 0) fail("B without a request");
            else begin
                automatic req_t w = wq.pop_front();
                if (m_bresp != (w.bad ? 2'b11 : 2'b00))
                    fail($sformatf("B resp %0d for %s write at %h", m_bresp, w.bad ? "bad" : "good", w.addr));
                n_b++; if (w.bad) n_berr++;
            end
        end
        if (rq.size() > max_rd_out) max_rd_out = rq.size();
        if (wq.size() > max_wr_out) max_wr_out = wq.size();
    end

    // random READY from the manager
    always @(negedge clk) begin
        m_rready = $urandom_range(0, 3) != 0;
        m_bready = $urandom_range(0, 4) != 0;
    end

    function automatic logic [31:0] pick(bit bad, logic [31:0] base, int len);
        if (bad) return LIMIT + 32'($urandom_range(0, 255)) * 4;
        return base + 32'($urandom_range(0, 511 - len)) * 4;
    endfunction

    localparam int N = 2000;
    task automatic reads();
        repeat (N) begin
            automatic int len = $urandom_range(0, 15);
            automatic bit bad = $urandom_range(0, 3) == 0;
            @(negedge clk);
            m_arvalid = 1; m_arlen = 8'(len); m_araddr = pick(bad, 32'h000, len);
            do @(posedge clk); while (!m_arready);
            #1 m_arvalid = 0;
            repeat ($urandom_range(0, 2)) @(posedge clk);
        end
    endtask

    task automatic writes();
        repeat (N) begin
            automatic int len = $urandom_range(0, 15);
            automatic bit bad = $urandom_range(0, 3) == 0;
            automatic logic [31:0] a = pick(bad, 32'h800, len);
            @(negedge clk);
            m_awvalid = 1; m_awlen = 8'(len); m_awaddr = a;
            do @(posedge clk); while (!m_awready);
            #1 m_awvalid = 0;
            for (int i = 0; i <= len; i++) begin
                automatic logic [31:0] d = $urandom;
                @(negedge clk);
                m_wvalid = 1; m_wdata = d; m_wlast = i == len;
                do @(posedge clk); while (!m_wready);
                #1 m_wvalid = 0; m_wlast = 0;
                if (!bad) exp_mem[a[11:2] + i] = d;
            end
        end
    endtask

    initial begin
        repeat (3) @(posedge clk);
        rst_n = 1;
        fork reads(); writes(); join
        repeat (2000) @(posedge clk);
        if (rq.size() != 0) fail($sformatf("%0d reads without their last beat", rq.size()));
        if (wq.size() != 0) fail($sformatf("%0d writes without B", wq.size()));
        foreach (mem[i]) if (mem[i] !== exp_mem[i]) fail($sformatf("memory word %0d", i));
        if (max_rd_out < 2 || max_wr_out < 2) fail("never more than one burst outstanding");
        if (errors == 0)
            $display("TB_WINDOW PASS: %0d reads (%0d DECERR), %0d writes (%0d DECERR), up to %0d/%0d outstanding",
                     n_r, n_rerr, n_b, n_berr, max_rd_out, max_wr_out);
        else begin
            $display("TB_WINDOW FAIL: %0d errors", errors);
            $fatal(1);
        end
        $finish;
    end
endmodule
