// Unit bench for the MVU v2 RTL: mvu -> axi_window (random stalls, DECERR) -> axi_sram
// -> word memory with random latency.
//
// 1. Golden scenarios (+scenarios=file from spec/gen_vectors.py): initial memory, the
//    exact expected burst sequence, end state and the whole final memory are compared.
// 2. Register tests: reset values, W1C, interrupt line, START while busy, ABORT while idle.
// 3. Abort in the middle of a chain at random times, then a clean next job.
// 4. Constrained-random chains (+random=N) with an independent SV reference, placed
//    near 4 KB boundaries, with injected BAD_DIM errors.
// Coverage: covergroups (dims cross, error codes, end kinds, page splits) plus
// hand-counted ROWSxCOLS bins. Any mismatch is fatal at the end (exit code != 0).
`timescale 1ns/1ps
module tb_mvu;
    localparam int MEM_WORDS = 16384;  // 64 KiB DMA window
    localparam logic [7:0] A_ID = 8'h00, A_CTRL = 8'h04, A_STATUS = 8'h08, A_IRQ_EN = 8'h0C,
                           A_DESC = 8'h10, A_ERR_CODE = 8'h14, A_ERR_ADDR = 8'h18,
                           A_DONE_COUNT = 8'h1C, A_CYCLES = 8'h20;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    // ---- DUT and memory side ------------------------------------------------------------
    logic        s_valid = 0, s_ready, irq;
    logic [7:0]  s_addr = 0;
    logic [31:0] s_wdata = 0, s_rdata;
    logic [3:0]  s_wstrb = 0;

    logic m_arvalid, m_arready, m_rvalid, m_rready, m_rlast, m_awvalid, m_awready;
    logic m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
    logic [31:0] m_araddr, m_rdata, m_awaddr, m_wdata;
    logic [7:0]  m_arlen, m_awlen;
    logic [1:0]  m_rresp, m_bresp;

    logic sb_arvalid, sb_arready, sb_rvalid, sb_rready, sb_rlast, sb_awvalid, sb_awready;
    logic sb_wvalid, sb_wready, sb_wlast, sb_bvalid, sb_bready;
    logic [31:0] sb_araddr, sb_rdata, sb_awaddr, sb_wdata;
    logic [7:0]  sb_arlen, sb_awlen;
    logic [1:0]  sb_rresp, sb_bresp;

    logic        mem_valid, mem_ready;
    logic [31:0] mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  mem_wstrb;

    mvu dut (
        .clk, .rst_n,
        .s_valid, .s_addr, .s_wdata, .s_wstrb, .s_ready, .s_rdata, .irq,
        .m_arvalid, .m_arready, .m_araddr, .m_arlen,
        .m_rvalid, .m_rready, .m_rdata, .m_rresp, .m_rlast,
        .m_awvalid, .m_awready, .m_awaddr, .m_awlen,
        .m_wvalid, .m_wready, .m_wdata, .m_wlast,
        .m_bvalid, .m_bready, .m_bresp
    );

    axi_window #(.LIMIT(32'h0001_0000), .STALL(1), .SEED(16'h1D0F)) u_win (
        .clk, .rst_n,
        .m_arvalid, .m_arready, .m_araddr, .m_arlen, .m_rvalid, .m_rready, .m_rdata, .m_rresp,
        .m_rlast, .m_awvalid, .m_awready, .m_awaddr, .m_awlen, .m_wvalid, .m_wready, .m_wdata,
        .m_wlast, .m_bvalid, .m_bready, .m_bresp,
        .s_arvalid(sb_arvalid), .s_arready(sb_arready), .s_araddr(sb_araddr), .s_arlen(sb_arlen), .s_rvalid(sb_rvalid), .s_rready(sb_rready), .s_rdata(sb_rdata), .s_rresp(sb_rresp),
        .s_rlast(sb_rlast), .s_awvalid(sb_awvalid), .s_awready(sb_awready), .s_awaddr(sb_awaddr), .s_awlen(sb_awlen), .s_wvalid(sb_wvalid), .s_wready(sb_wready), .s_wdata(sb_wdata),
        .s_wlast(sb_wlast), .s_bvalid(sb_bvalid), .s_bready(sb_bready), .s_bresp(sb_bresp)
    );

    axi_sram u_sram (
        .clk, .rst_n,
        .arvalid(sb_arvalid), .arready(sb_arready), .araddr(sb_araddr), .arlen(sb_arlen),
        .rvalid(sb_rvalid), .rready(sb_rready), .rdata(sb_rdata), .rresp(sb_rresp), .rlast(sb_rlast),
        .awvalid(sb_awvalid), .awready(sb_awready), .awaddr(sb_awaddr), .awlen(sb_awlen),
        .wvalid(sb_wvalid), .wready(sb_wready), .wdata(sb_wdata), .wlast(sb_wlast),
        .bvalid(sb_bvalid), .bready(sb_bready), .bresp(sb_bresp),
        .mem_valid, .mem_addr, .mem_wdata, .mem_wstrb, .mem_ready, .mem_rdata
    );

    // word memory with random latency 0..3 cycles
    logic [31:0] mem [0:MEM_WORDS-1];
    int unsigned lat = 0;
    always_ff @(posedge clk) begin
        mem_ready <= 1'b0;
        if (mem_valid && !mem_ready) begin
            if (lat == 0) begin
                mem_ready <= 1'b1;
                mem_rdata <= mem[mem_addr[15:2]];
                if (|mem_wstrb) mem[mem_addr[15:2]] <= mem_wdata;
                lat <= $urandom_range(0, 3);
            end else begin
                lat <= lat - 1;
            end
        end
    end

    // ---- burst monitor at the MVU's manager port -------------------------------------
    string bursts[$];
    always @(posedge clk) begin
        if (m_arvalid && m_arready) bursts.push_back($sformatf("r %08x %0d", m_araddr, m_arlen + 1));
        if (m_awvalid && m_awready) bursts.push_back($sformatf("w %08x %0d", m_awaddr, m_awlen + 1));
    end
    // Bus-only observations (no look inside the DUT, so they also work on the
    // gate-level netlist): page splits = a read burst that continues the previous one
    // at a 4 KB boundary.
    int n_splits = 0;
    logic [31:0] ar_next = '0;
    always @(posedge clk) if (m_arvalid && m_arready) begin
        if (m_araddr[11:0] == 12'h000 && m_araddr == ar_next) n_splits++;
        ar_next <= m_araddr + 32'(4 * (m_arlen + 1));
    end

    // ---- coverage -------------------------------------------------------------------------
    logic [3:0] cov_rows, cov_cols;
    logic [2:0] cov_code;
    logic [1:0] cov_end;  // 0 done, 1 err, 2 aborted
    covergroup cg_desc;
        cp_rows: coverpoint cov_rows { bins r[] = {[1:8]}; }
        cp_cols: coverpoint cov_cols { bins c[] = {[1:8]}; }
        x_dims: cross cp_rows, cp_cols;
    endgroup
    covergroup cg_end;
        cp_end: coverpoint cov_end { bins done = {0}; bins err = {1}; bins aborted = {2}; }
        cp_code: coverpoint cov_code { bins code[] = {[0:4]}; }
    endgroup
    cg_desc cgd = new;
    cg_end  cge = new;
    bit seen[9][9];
    int n_seen = 0;

    // Completed jobs, seen on the bus: the write-back of a descriptor (an address that
    // was fetched as a 5-word descriptor) with completion code 0 carries rows and cols.
    bit          is_desc [logic [31:0]];
    logic [31:0] aw_q;
    always @(posedge clk) begin
        if (m_arvalid && m_arready && m_arlen == 8'd4) is_desc[m_araddr] = 1'b1;
        if (m_awvalid && m_awready) aw_q <= m_awaddr;
        if (m_wvalid && m_wready && m_wlast && is_desc.exists(aw_q) && m_wdata[27:24] == 4'd0
            && m_wdata[31] == 1'b0) begin
            cov_rows = m_wdata[3:0];
            cov_cols = m_wdata[11:8];
            cgd.sample();
            seen[cov_rows][cov_cols] = 1'b1;
        end
    end

    // ---- helpers ----------------------------------------------------------------------------
    int errors = 0, n_scen = 0, n_rand = 0, n_abort = 0, n_aborted = 0, n_beats = 0;
    always @(posedge clk) if ((m_rvalid && m_rready) || (m_wvalid && m_wready)) n_beats++;

    task automatic fail(input string msg);
        errors++;
        if (errors <= 20) $display("ERROR: %s", msg);
    endtask

    task automatic reg_write(input logic [7:0] a, input logic [31:0] d,
                             input logic [3:0] strb = 4'hF);
        @(negedge clk);
        s_valid = 1; s_addr = a; s_wdata = d; s_wstrb = strb;
        @(negedge clk);
        s_valid = 0; s_wstrb = 0;
    endtask

    task automatic reg_read(input logic [7:0] a, output logic [31:0] d);
        @(negedge clk);
        s_valid = 1; s_addr = a; s_wstrb = 0;
        #1 d = s_rdata;
        @(negedge clk);
        s_valid = 0;
    endtask

    task automatic wait_idle(output logic [31:0] st);
        int n = 0;
        do begin
            reg_read(A_STATUS, st);
            n++;
        end while (st[0] && n < 100000);
        if (st[0]) fail("timeout: unit still busy");
    endtask

    task automatic do_reset();
        rst_n = 0;
        repeat (3) @(posedge clk);
        rst_n = 1;
        @(negedge clk);
    endtask

    function automatic int signed sx8(input logic [7:0] b);
        return {{24{b[7]}}, b};
    endfunction

    // ---- 1. golden scenarios ----------------------------------------------------------------
    task automatic run_scenarios(input string path);
        int fd, n, code, dcount, beats;
        string line, name, kind, got;
        logic [31:0] a, w, desc, st, exp_st, exp_addr, v;
        logic [31:0] expect_mem [0:MEM_WORDS-1];
        string exp_bursts[$];
        fd = $fopen(path, "r");
        if (fd == 0) begin fail({"cannot open ", path}); return; end
        while ($fgets(line, fd)) begin
            case (line.substr(0, 0))
                "S": begin
                    n = $sscanf(line, "S %s %h", name, desc);
                    for (int i = 0; i < MEM_WORDS; i++) begin mem[i] = 0; expect_mem[i] = 0; end
                    exp_bursts.delete();
                end
                "M": begin
                    n = $sscanf(line, "M %h %h", a, w);
                    if (a >= 4 * MEM_WORDS) fail($sformatf("scenario %s: M at %h outside the bench memory", name, a));
                    mem[a[15:2]] = w;
                end
                "B": begin
                    n = $sscanf(line, "B %s %h %d", kind, a, beats);
                    exp_bursts.push_back($sformatf("%s %08x %0d", kind, a, beats));
                end
                "E": n = $sscanf(line, "E %h %d %h %d", exp_st, code, exp_addr, dcount);
                "C": begin
                    n = $sscanf(line, "C %h %h", a, w);
                    if (a >= 4 * MEM_WORDS) fail($sformatf("scenario %s: C at %h outside the bench memory", name, a));
                    expect_mem[a[15:2]] = w;
                end
                "X": begin
                    bursts.delete();
                    reg_write(A_IRQ_EN, $urandom_range(0, 1) ? 32'hE : 32'h0);
                    reg_write(A_DESC, desc);
                    reg_write(A_CTRL, 32'h1);
                    wait_idle(st);
                    n_scen++;
                    if (st[3:1] != exp_st[3:1]) fail($sformatf("%s: STATUS %h, expected %h", name, st, exp_st));
                    reg_read(A_ERR_CODE, v);
                    if (v != code) fail($sformatf("%s: ERR_CODE %0d, expected %0d", name, v, code));
                    reg_read(A_ERR_ADDR, v);
                    if (v != exp_addr) fail($sformatf("%s: ERR_ADDR %h, expected %h", name, v, exp_addr));
                    reg_read(A_DONE_COUNT, v);
                    if (v != dcount) fail($sformatf("%s: DONE_COUNT %0d, expected %0d", name, v, dcount));
                    if (bursts.size() != exp_bursts.size())
                        fail($sformatf("%s: %0d bursts, expected %0d", name, bursts.size(), exp_bursts.size()));
                    else foreach (bursts[i])
                        if (bursts[i] != exp_bursts[i])
                            fail($sformatf("%s: burst %0d '%s', expected '%s'", name, i, bursts[i], exp_bursts[i]));
                    for (int i = 0; i < MEM_WORDS; i++)
                        if (mem[i] != expect_mem[i]) begin
                            fail($sformatf("%s: mem[%h] = %h, expected %h", name, 4 * i, mem[i], expect_mem[i]));
                            break;
                        end
                    cov_end = st[1] ? 2'd0 : 2'd1;
                    cov_code = code[2:0];
                    cge.sample();
                    reg_write(A_STATUS, 32'hE);
                end
                default: ;
            endcase
        end
        $fclose(fd);
    endtask

    // ---- 2. register tests ----------------------------------------------------------------
    task automatic register_tests();
        logic [31:0] v, st;
        // reset values
        reg_read(A_ID, v);
        if (v != 32'h4D56_5502) fail($sformatf("ID %h", v));
        for (int i = 1; i <= 8; i++) begin
            reg_read(8'(4 * i), v);
            if (v != 0) fail($sformatf("reset value of offset %h is %h", 4 * i, v));
        end
        reg_read(8'h24, v);
        if (v != 0) fail("reserved offset 0x24 not 0");
        // one valid job: desc at 0x100, operands after it
        for (int i = 0; i < MEM_WORDS; i++) mem[i] = 0;
        mem['h100 >> 2] = 32'h8000_0101;  // OWN, 1x1
        mem['h104 >> 2] = 32'h200;
        mem['h108 >> 2] = 32'h210;
        mem['h10C >> 2] = 32'h220;
        mem['h200 >> 2] = 32'h0000_0003;
        mem['h210 >> 2] = 32'h0000_00FE;  // -2
        reg_write(A_IRQ_EN, 32'hFFFF_FFFF);
        reg_read(A_IRQ_EN, v);
        if (v != 32'hE) fail($sformatf("IRQ_EN reads %h, expected e", v));
        reg_write(A_DESC, 32'h100);
        // 32-bit access only: byte and halfword stores are ignored
        reg_write(A_DESC, 32'h0101_0101, 4'h1);
        reg_write(A_CTRL, 32'h0101_0101, 4'h3);
        reg_read(A_DESC, v);
        reg_read(A_STATUS, st);
        if (v != 32'h100 || st != 0) fail($sformatf("partial write took effect: DESC %h STATUS %h", v, st));
        reg_write(A_CTRL, 32'h2);  // ABORT while idle: ignored
        reg_write(A_CTRL, 32'h1);
        reg_write(A_CTRL, 32'h1);  // START while busy: ignored
        wait_idle(st);
        if (st[3:1] != 3'b001) fail($sformatf("STATUS after job %h", st));
        if (mem['h220 >> 2] != 32'hFFFF_FFFA) fail($sformatf("result %h, expected -6", mem['h220 >> 2]));
        if (!irq) fail("irq not raised by DONE");
        // W1C: writing 0 or other bits keeps DONE; writing DONE clears it and the irq
        reg_write(A_STATUS, 32'h0);
        reg_read(A_STATUS, st);
        if (!st[1]) fail("write 0 cleared DONE");
        reg_write(A_STATUS, 32'hC);
        reg_read(A_STATUS, st);
        if (!st[1]) fail("writing ERR|ABORTED cleared DONE");
        reg_write(A_STATUS, 32'h2);
        reg_read(A_STATUS, st);
        if (st[1]) fail("W1C did not clear DONE");
        if (irq) fail("irq still high after W1C");
        // irq disabled: DONE without irq
        reg_write(A_IRQ_EN, 32'h0);
        mem['h100 >> 2] = 32'h8000_0101;
        reg_write(A_CTRL, 32'h1);
        wait_idle(st);
        if (irq) fail("irq high while IRQ_EN = 0");
        reg_write(A_STATUS, 32'hE);
    endtask

    // ---- 3. abort in the middle of a chain --------------------------------------------------
    task automatic abort_test(input int delay);
        logic [31:0] st, cnt, d;
        int n = 8;
        for (int i = 0; i < MEM_WORDS; i++) mem[i] = 0;
        for (int k = 0; k < n; k++) begin
            d = 32'h1000 + 32 * k;
            mem[d[15:2]]     = 32'h8000_0808;
            mem[d[15:2] + 1] = 32'h2000;
            mem[d[15:2] + 2] = 32'h2100;
            mem[d[15:2] + 3] = 32'h3000 + 32 * k;
            mem[d[15:2] + 4] = k + 1 < n ? d + 32 : 0;
        end
        for (int i = 0; i < 16; i++) mem[('h2000 >> 2) + i] = 32'h0101_0101;
        mem['h2100 >> 2] = 32'h0101_0101;
        mem['h2104 >> 2] = 32'h0101_0101;
        reg_write(A_IRQ_EN, 32'h8);
        reg_write(A_DESC, 32'h1000);
        reg_write(A_CTRL, 32'h1);
        repeat (delay) @(posedge clk);
        reg_write(A_CTRL, 32'h2);
        wait_idle(st);
        reg_read(A_DONE_COUNT, cnt);
        n_abort++;
        if (st[3]) n_aborted++;
        // an 8-descriptor chain takes hundreds of cycles: an early abort must be taken
        if (delay < 40 && !st[3]) fail($sformatf("abort after %0d cycles not taken", delay));
        if (st[3]) begin
            if (!irq) fail("ABORTED without irq");
            if (cnt >= n) fail("aborted, but all descriptors done");
        end else if (!(st[1] && cnt == n)) fail($sformatf("abort test: STATUS %h, count %0d", st, cnt));
        // completed descriptors written back, the rest untouched
        for (int k = 0; k < n; k++) begin
            d = 32'h1000 + 32 * k;
            if (k < cnt && mem[d[15:2]] != 32'h0000_0808) fail($sformatf("desc %0d not written back", k));
            if (k >= cnt && mem[d[15:2]] != 32'h8000_0808) fail($sformatf("desc %0d touched after abort", k));
            if (k < cnt && mem[('h3000 + 32 * k) >> 2] != 8) fail($sformatf("result of desc %0d wrong", k));
        end
        cov_end = st[3] ? 2'd2 : 2'd0;
        cov_code = 0;
        cge.sample();
        // the next job is clean: re-arm the last descriptor alone
        reg_write(A_STATUS, 32'hE);
        d = 32'h1000 + 32 * (n - 1);
        mem[d[15:2]] = 32'h8000_0808;
        mem[('h3000 + 32 * (n - 1)) >> 2] = 0;
        reg_write(A_DESC, d);
        reg_write(A_CTRL, 32'h1);
        wait_idle(st);
        reg_read(A_DONE_COUNT, cnt);
        if (!(st[1] && cnt == 1 && mem[('h3000 + 32 * (n - 1)) >> 2] == 8))
            fail($sformatf("job after abort: STATUS %h count %0d", st, cnt));
        reg_write(A_STATUS, 32'hE);
    endtask

    // ---- 4. constrained-random chains ---------------------------------------------------------
    class Job;
        rand bit [3:0]  rows, cols;
        rand bit [11:0] page_off;  // placement of the matrix inside a 4 KB page
        constraint c_dims {
            rows dist {[1:8] :/ 90, 0 :/ 5, 9 :/ 5};
            cols dist {[1:8] :/ 95, 9 :/ 5};
        }
        constraint c_place {
            page_off[1:0] == 0;
            page_off dist {[12'hF80:12'hFFC] :/ 60, [12'h200:12'hF7C] :/ 40};
        }
    endclass

    task automatic random_chain();
        Job jobs[$];
        Job j;
        logic [31:0] st, v, desc[$], mat[$], vec[$], dst[$];
        int n, first_bad, exp_count;
        logic signed [31:0] y;
        for (int i = 0; i < MEM_WORDS; i++) mem[i] = 0;
        n = $urandom_range(1, 5);
        first_bad = -1;
        for (int k = 0; k < n; k++) begin
            j = new;
            if (!j.randomize()) fail("randomize failed");
            jobs.push_back(j);
            if (first_bad < 0 && !(j.rows >= 1 && j.rows <= 8 && j.cols >= 1 && j.cols <= 8)) first_bad = k;
            // one 4 KB page per job (0x2000, 0x3000, ...): descriptor, vector and result
            // at its start, the matrix at page_off (often crossing into the next page)
            desc.push_back(32'h1000 * (k + 2) + 32'h100);
            mat.push_back(32'h1000 * (k + 2) + {20'b0, j.page_off});
            vec.push_back(desc[k] + 32'h40);
            dst.push_back(desc[k] + 32'h80);
        end
        for (int k = 0; k < n; k++) begin
            for (int i = 0; i < 16; i++) mem[(mat[k] >> 2) + i] = $urandom;
            mem[vec[k] >> 2] = $urandom;
            mem[(vec[k] >> 2) + 1] = $urandom;
            for (int r = 0; r < 8; r++) mem[(dst[k] >> 2) + r] = 32'h5A5A_5A5A;
            mem[desc[k] >> 2]       = 32'h8000_0000 | {jobs[k].cols, 8'b0} | jobs[k].rows;
            mem[(desc[k] >> 2) + 1] = mat[k];
            mem[(desc[k] >> 2) + 2] = vec[k];
            mem[(desc[k] >> 2) + 3] = dst[k];
            mem[(desc[k] >> 2) + 4] = k + 1 < n ? desc[k + 1] : 0;
        end
        reg_write(A_DESC, desc[0]);
        reg_write(A_CTRL, 32'h1);
        wait_idle(st);
        n_rand++;
        exp_count = first_bad < 0 ? n : first_bad;
        reg_read(A_DONE_COUNT, v);
        if (v != exp_count) fail($sformatf("random chain: count %0d, expected %0d", v, exp_count));
        if (first_bad < 0 ? !st[1] : !st[2]) fail($sformatf("random chain: STATUS %h", st));
        for (int k = 0; k < exp_count; k++)
            for (int r = 0; r < jobs[k].rows; r++) begin
                y = 0;
                for (int c = 0; c < jobs[k].cols; c++)
                    y += sx8(mem[(mat[k] >> 2) + 2 * r + c / 4][8 * (c % 4) +: 8])
                         * sx8(mem[(vec[k] >> 2) + c / 4][8 * (c % 4) +: 8]);
                if (mem[(dst[k] >> 2) + r] != y)
                    fail($sformatf("random chain job %0d row %0d: %h, expected %h", k, r, mem[(dst[k] >> 2) + r], y));
            end
        if (first_bad >= 0) begin
            reg_read(A_ERR_CODE, v);
            if (v != 1) fail($sformatf("random chain: ERR_CODE %0d, expected 1", v));
            if (mem[desc[first_bad] >> 2] != ({jobs[first_bad].cols, 8'b0} | jobs[first_bad].rows | 32'h0100_0000))
                fail("random chain: bad descriptor not written back with code 1");
        end
        reg_write(A_STATUS, 32'hE);
    endtask

    // ---- main ----------------------------------------------------------------------------------
    initial begin
        string path;
        int n_random = 200;
        void'($value$plusargs("random=%d", n_random));
        do_reset();
        register_tests();
        if ($value$plusargs("scenarios=%s", path)) run_scenarios(path);
        // from "abort right after START" to "abort after the chain is done"
        for (int d = 0; d < 300; d++) abort_test(d * 7);
        if (n_aborted == 0 || n_aborted == n_abort)
            fail($sformatf("abort sweep: %0d of %0d aborted, both outcomes needed", n_aborted, n_abort));
        for (int i = 0; i < n_random; i++) random_chain();
        $display("TB_MVU: %0d golden scenarios, %0d abort runs (%0d aborted), %0d random chains, %0d bus beats, %0d page splits",
                 n_scen, n_abort, n_aborted, n_rand, n_beats, n_splits);
        foreach (seen[r, c]) if (r >= 1 && c >= 1 && seen[r][c]) n_seen++;
        $display("TB_MVU: coverage dims %0d/64 bins, covergroups dims %0.1f %%, end/codes %0.1f %%",
                 n_seen, cgd.get_coverage(), cge.get_coverage());
        if (errors != 0) begin
            $display("TB_MVU: FAIL (%0d errors)", errors);
            $fatal(1);
        end
        $display("TB_MVU: PASS");
        $finish;
    end
endmodule
