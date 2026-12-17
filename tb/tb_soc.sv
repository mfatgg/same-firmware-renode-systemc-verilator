// SoC testbench: loads the firmware image, decodes the UART line like a real
// receiver, writes the console to +uartlog=FILE and ends on the finisher write.
`timescale 1ns / 1ps

module tb_soc;
    logic clk = 1'b0, rst_n = 1'b0;
    always #5 clk = ~clk;  // 100 MHz

    logic        ser_tx;
    logic        finish_valid;
    logic [31:0] finish_code;

    soc dut (
        .clk, .rst_n, .ser_tx, .ser_rx(1'b1), .finish_valid, .finish_code
    );

    int    log_fd = 0;
    string line = "";
    int    n_chars = 0;
    longint cycles = 0;

    always @(posedge clk) cycles++;

    // ---- UART receiver: start bit, 8 data bits LSB first, stop bit --------------
    task automatic wait_cycles(int n);
        repeat (n) @(posedge clk);
    endtask

    initial begin : uart_rx
        logic [7:0] ch;
        int bit_cycles;
        forever begin
            @(negedge ser_tx);
            bit_cycles = int'(dut.u_uart.cfg_divider) + 2;  // simpleuart bit time
            wait_cycles(bit_cycles + bit_cycles / 2);       // middle of data bit 0
            for (int b = 0; b < 8; b++) begin
                ch[b] = ser_tx;
                wait_cycles(bit_cycles);
            end
            if (ser_tx !== 1'b1) $fatal(1, "UART framing error");
            n_chars++;
            if (log_fd != 0) $fwrite(log_fd, "%c", ch);
            if (ch == 8'h0A) begin
                $display("uart: %s", line);
                line = "";
            end else begin
                line = {line, string'(ch)};
            end
        end
    end

    initial begin
        string fw, log_path;
        if (!$value$plusargs("firmware=%s", fw)) $fatal(1, "need +firmware=FILE.hex");
        $readmemh(fw, dut.sram);
        if ($value$plusargs("uartlog=%s", log_path)) log_fd = $fopen(log_path, "wb");

        repeat (10) @(posedge clk);
        rst_n = 1'b1;

        wait (finish_valid);
        // let the last character leave the UART
        wait_cycles(20 * (int'(dut.u_uart.cfg_divider) + 2) * 10);
        if (log_fd != 0) $fclose(log_fd);
        $display("tb_soc: finisher code %0d after %0d cycles, %0d UART chars",
                 finish_code, cycles, n_chars);
        if (finish_code != 0) $fatal(1, "tb_soc: FAIL");
        $display("tb_soc: PASS");
        $finish;
    end

    // Watchdog: a hung firmware (e.g. a lost interrupt wakeup) never writes the finisher.
    initial begin
        longint limit = 50_000_000;
        void'($value$plusargs("watchdog=%d", limit));
        wait (rst_n);
        while (cycles < limit) @(posedge clk);
        $display("tb_soc: watchdog: no finisher write after %0d cycles", cycles);
        if (log_fd != 0) $fclose(log_fd);
        $fatal(1, "tb_soc: watchdog");
    end
endmodule
