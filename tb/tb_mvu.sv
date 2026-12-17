// Unit testbench for rtl/mvu.sv (Verilator --timing).
//
// - golden vectors from spec/gen_vectors.py (+vectors=FILE)
// - constrained-random jobs (+random=N), extreme values weighted up
// - memory model with random ready latency on the DMA port
// - scoreboard with its own reference (independent of the RTL function)
// - error cases, START-while-busy, untouched memory beyond ROWS
// - simple coverage: every ROWS x COLS pair must be hit
`timescale 1ns / 1ps

class MvuJob;
    rand bit [3:0] rows;
    rand bit [3:0] cols;
    rand byte      mat[64];
    rand byte      vec[8];

    constraint c_dims { rows inside {[1:8]}; cols inside {[1:8]}; }
    constraint c_mat  { foreach (mat[i]) mat[i] dist { -128 := 2, 127 := 2, 0 := 1, [-127:126] :/ 20 }; }
    constraint c_vec  { foreach (vec[i]) vec[i] dist { -128 := 2, 127 := 2, 0 := 1, [-127:126] :/ 20 }; }

    // Reference model, written independently of the RTL.
    function int expected(int r);
        int acc = 0;
        for (int c = 0; c < int'(cols); c++) acc += int'(mat[8 * r + c]) * int'(vec[c]);
        return acc;
    endfunction
endclass

module tb_mvu;
    localparam int MAT = 32'h1000, VEC = 32'h1100, DST = 32'h1200;
    localparam logic [31:0] SENTINEL = 32'h5A5A_5A5A;

    logic clk = 1'b0, rst_n = 1'b0;
    always #5 clk = ~clk;

    logic        s_valid = 1'b0;
    logic [7:0]  s_addr = '0;
    logic [31:0] s_wdata = '0;
    logic [3:0]  s_wstrb = '0;
    logic        s_ready;
    logic [31:0] s_rdata;
    logic        m_valid, m_ready;
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic [3:0]  m_wstrb;

    mvu dut (.*);

    // ---- memory model: 16 KiB, random latency 0..3 cycles per beat --------
    logic [31:0] mem[4096];
    logic        ready_q = 1'b0;
    logic [31:0] rdata_q = '0;
    int          wait_cnt = 0;
    int          beats = 0;
    assign m_ready = ready_q;
    assign m_rdata = rdata_q;

    always @(posedge clk) begin
        if (ready_q) begin
            ready_q  <= 1'b0;
            wait_cnt <= $urandom_range(0, 3);
        end else if (m_valid) begin
            if (wait_cnt == 0) begin
                ready_q <= 1'b1;
                rdata_q <= mem[m_addr[13:2]];
                if (m_wstrb == 4'hF) mem[m_addr[13:2]] <= m_wdata;
                beats++;
            end else begin
                wait_cnt <= wait_cnt - 1;
            end
        end
    end

    // ---- register driver --------------------------------------------------
    task automatic reg_write(input logic [7:0] a, input logic [31:0] d);
        @(negedge clk);
        s_valid = 1'b1; s_addr = a; s_wdata = d; s_wstrb = 4'hF;
        @(negedge clk);
        s_valid = 1'b0; s_wstrb = 4'h0;
    endtask

    task automatic reg_read(input logic [7:0] a, output logic [31:0] d);
        @(negedge clk);
        s_valid = 1'b1; s_addr = a; s_wstrb = 4'h0;
        #1 d = s_rdata;
        @(negedge clk);
        s_valid = 1'b0;
    endtask

    int errors = 0, jobs = 0;
    int cov[9][9];

    function automatic void check(bit cond, string what);
        if (!cond) begin
            errors++;
            $display("MISMATCH: %s", what);
        end
    endfunction

    task automatic run_job(MvuJob j, input int mat_a, input int vec_a, input int dst_a,
                           input logic [31:0] dim, input bit probe_busy, output logic [31:0] st);
        for (int i = 0; i < 16; i++) mem[(DST >> 2) + i] = SENTINEL;
        for (int i = 0; i < 16; i++)
            mem[(MAT >> 2) + i] = {j.mat[4*i+3], j.mat[4*i+2], j.mat[4*i+1], j.mat[4*i]};
        mem[VEC >> 2]       = {j.vec[3], j.vec[2], j.vec[1], j.vec[0]};
        mem[(VEC >> 2) + 1] = {j.vec[7], j.vec[6], j.vec[5], j.vec[4]};
        reg_write(8'h0C, mat_a);
        reg_write(8'h10, vec_a);
        reg_write(8'h14, dst_a);
        reg_write(8'h18, dim);
        reg_write(8'h04, 32'h1);
        if (probe_busy) begin
            reg_write(8'h0C, 32'hDEAD_0000);   // ignored while busy
            reg_write(8'h04, 32'h1);           // START while busy: ignored
        end
        for (int t = 0; t < 1000; t++) begin
            reg_read(8'h08, st);
            if (st[1]) break;
        end
    endtask

    task automatic check_valid_job(MvuJob j);
        logic [31:0] st, m;
        run_job(j, MAT, VEC, DST, {20'b0, j.cols, 4'b0, j.rows}, 1'b1, st);
        jobs++;
        cov[j.rows][j.cols]++;
        check(st == 32'h2, $sformatf("status %h for %0dx%0d", st, j.rows, j.cols));
        reg_read(8'h0C, m);
        check(m == MAT, "MAT_ADDR changed while busy");
        for (int r = 0; r < 16; r++) begin
            logic [31:0] want = r < int'(j.rows) ? j.expected(r) : SENTINEL;
            check(mem[(DST >> 2) + r] == want,
                  $sformatf("job %0d %0dx%0d row %0d: got %0d want %0d", jobs, j.rows, j.cols,
                            r, $signed(mem[(DST >> 2) + r]), $signed(want)));
        end
    endtask

    task automatic check_error_job(int rows, int cols, int mo, int vo, int dof);
        MvuJob j = new();
        logic [31:0] st;
        int b0;
        void'(j.randomize());
        b0 = beats;
        run_job(j, MAT + mo, VEC + vo, DST + dof, {20'b0, 4'(cols), 4'b0, 4'(rows)}, 1'b0, st);
        check(st == 32'h6, $sformatf("error job %0dx%0d +%0d/%0d/%0d status %h", rows, cols,
                                     mo, vo, dof, st));
        check(beats == b0, "error job made bus accesses");
        for (int r = 0; r < 16; r++) check(mem[(DST >> 2) + r] == SENTINEL, "error job wrote");
    endtask

    initial begin
        string vec_file;
        int n_random = 1000, fd, n_vec = 0, hit = 0;
        logic [31:0] id;

        if (!$value$plusargs("random=%d", n_random)) n_random = 1000;
        repeat (4) @(negedge clk);
        rst_n = 1'b1;

        reg_read(8'h00, id);
        check(id == 32'h4D56_5501, "ID");

        // 1. golden vectors from the Python model
        if ($value$plusargs("vectors=%s", vec_file)) begin
            fd = $fopen(vec_file, "r");
            if (fd == 0) $fatal(1, "cannot open %s", vec_file);
            while (!$feof(fd)) begin
                MvuJob j = new();
                int rows, cols, v, got, expect_v;
                got = $fscanf(fd, "%d %d", rows, cols);
                if (got != 2) break;
                j.rows = 4'(rows);
                j.cols = 4'(cols);
                for (int i = 0; i < 64; i++) begin void'($fscanf(fd, "%d", v)); j.mat[i] = 8'(v); end
                for (int i = 0; i < 8; i++) begin void'($fscanf(fd, "%d", v)); j.vec[i] = 8'(v); end
                for (int r = 0; r < rows; r++) begin
                    void'($fscanf(fd, "%d", expect_v));
                    check(j.expected(r) == expect_v, "TB reference disagrees with golden model");
                end
                check_valid_job(j);
                n_vec++;
            end
            $fclose(fd);
        end

        // 2. constrained random
        for (int i = 0; i < n_random; i++) begin
            MvuJob j = new();
            if (!j.randomize()) $fatal(1, "randomize failed");
            check_valid_job(j);
        end

        // 3. error cases: bad dims, misaligned addresses
        check_error_job(0, 4, 0, 0, 0);
        check_error_job(4, 0, 0, 0, 0);
        check_error_job(9, 4, 0, 0, 0);
        check_error_job(4, 9, 0, 0, 0);
        check_error_job(15, 15, 0, 0, 0);
        check_error_job(4, 4, 1, 0, 0);
        check_error_job(4, 4, 0, 2, 0);
        check_error_job(4, 4, 0, 0, 3);

        for (int r = 1; r <= 8; r++)
            for (int c = 1; c <= 8; c++) hit += cov[r][c] > 0;

        $display("TB_MVU: %0d golden + %0d random jobs, 8 error jobs, %0d bus beats, coverage %0d/64 ROWSxCOLS, %0d errors",
                 n_vec, n_random, beats, hit, errors);
        if (n_random >= 500) check(hit == 64, "coverage: not all ROWS x COLS pairs hit");
        if (errors != 0) $fatal(1, "TB_MVU: FAIL");
        $display("TB_MVU: PASS");
        $finish;
    end

    initial begin
        #50ms;
        $fatal(1, "TB_MVU: global timeout");
    end
endmodule
