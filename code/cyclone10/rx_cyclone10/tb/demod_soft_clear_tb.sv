`timescale 1ns/1ps

module demod_soft_clear_tb;
    reg clk = 0;
    reg adc_valid = 0;
    reg [1:0] mode = 1;
    reg sweep = 0, config_apply = 0, frame_apply = 0;
    reg sample_valid = 0;
    reg signed [19:0] sample = 0;
    always #17 clk = !clk;

    rx_cyclone10 dut (
        .FPGA_CLK(clk), .ACLK_FPGA(1'b0), .ADC_BCLK(1'b0),
        .ADC_FSYNC(1'b0), .ADC_SDOUT(1'b0), .ADC_SCL(), .ADC_SDA(),
        .SPI1_MOSI(1'b0), .SPI1_MISO(), .SPI1_SCK(1'b0), .SPI1_NSS(1'b1),
        .SPI3_MOSI(1'b0), .SPI3_MISO(), .SPI3_SCK(1'b0), .SPI3_NSS(1'b1)
    );

    task seed_state;
        begin
            @(negedge clk);
            dut.u_demod.correlator.fill_count = 9'd17;
            dut.u_demod.noise_tracker.noise_ready = 1'b1;
            dut.u_symbol_sync.bit_valid = 1'b1;
            dut.u_ook_correlator.fill_count = 10'd19;
            dut.u_ook_symbol_sync.bit_valid = 1'b1;
            dut.signaltap_symbol_debug = 51'd23;
            dut.signaltap_symbol_valid = 1'b1;
        end
    endtask

    task check_fsk(input clear);
        begin
            if (dut.u_demod.correlator.fill_count !== (clear ? 9'd0 : 9'd17) ||
                dut.noise_ready !== !clear ||
                dut.signaltap_symbol_debug !== (clear ? 51'd0 : 51'd23) ||
                (clear && (dut.fsk_bit_valid !== 0 || dut.signaltap_symbol_valid !== 0)))
                $fatal(1, "FSK clear=%0d mode=%0d sweep=%0d config=%0d frame=%0d",
                       clear, mode, sweep, config_apply, frame_apply);
        end
    endtask

    task check_ook(input clear);
        begin
            if (dut.u_ook_correlator.fill_count !== (clear ? 0 : 19) ||
                (clear && dut.ook_bit_valid !== 0))
                $fatal(1, "OOK clear=%0d mode=%0d sweep=%0d config=%0d", clear, mode, sweep, config_apply);
        end
    endtask

    task check_ook_window(input integer bias);
        integer j, index, sum_i, sum_q;
        integer history_i [0:79], history_q [0:79];
        begin
            sum_i = 0;
            sum_q = 0;
            for (j = 0; j < 200; j = j + 1) begin
                @(negedge clk);
                if ((j % 9) == 0) begin
                    sample_valid = 0;
                    @(negedge clk);
                end
                sample_valid = 1;
                sample = j + bias;
                index = j % 80;
                if (j >= 80) begin
                    sum_i = sum_i - history_i[index];
                    sum_q = sum_q - history_q[index];
                end
                history_i[index] = $signed(sample) * $signed(dut.u_ook_correlator.lut_i(index));
                history_q[index] = $signed(sample) * $signed(dut.u_ook_correlator.lut_q(index));
                sum_i = sum_i + history_i[index];
                sum_q = sum_q + history_q[index];
                @(posedge clk); #1;
                if ($signed(dut.u_ook_correlator.i_acc) !== sum_i ||
                    $signed(dut.u_ook_correlator.q_acc) !== sum_q)
                    $fatal(1, "OOK window mismatch on sample %0d (bias %0d)", j, bias);
            end
            @(negedge clk); sample_valid = 0;
        end
    endtask

    initial begin
        force dut.async_reset_n = 1'b1;
        force dut.adc_stream_valid = adc_valid;
        force dut.rx_mode_active = mode;
        force dut.sweep_active = sweep;
        force dut.config_apply_pulse = config_apply;
        force dut.frame_mode_apply_pulse = frame_apply;
        force dut.demod_sample_valid = sample_valid;
        force dut.demod_sample_data = sample;
        @(negedge clk);
        adc_valid = 1;
        @(posedge clk); #1;
        if (dut.rst_chain_n !== 0) $fatal(1, "chain reset released early");
        @(posedge clk); #1;
        if (dut.rst_chain_n !== 1) $fatal(1, "chain reset did not release");

        seed_state(); #2; mode = 2; #1;
        check_fsk(0); check_ook(0);
        @(posedge clk); #1; check_fsk(1); check_ook(0);

        seed_state(); #2; sweep = 1; #1;
        check_fsk(0); check_ook(0);
        if (dut.bit_valid !== 0) $fatal(1, "old bit leaked to parser during sweep");
        @(posedge clk); #1; check_fsk(1); check_ook(1);
        @(negedge clk); sweep = 0;

        seed_state(); #2; config_apply = 1; #1;
        check_fsk(0); check_ook(0);
        @(posedge clk); #1; check_fsk(1); check_ook(1);
        @(negedge clk); config_apply = 0;

        seed_state(); #2; frame_apply = 1; #1;
        check_fsk(0); check_ook(0);
        @(posedge clk); #1; check_fsk(1); check_ook(0);
        @(negedge clk); frame_apply = 0;

        seed_state(); #2; mode = 1; #1; check_fsk(0); check_ook(0);
        @(posedge clk); #1; check_ook(1);

        seed_state(); #2; adc_valid = 0; #1;
        if (dut.rst_chain_n !== 0) $fatal(1, "chain reset did not assert asynchronously");
        check_fsk(1); check_ook(1);

        @(negedge clk); adc_valid = 1; mode = 2;
        repeat (3) @(posedge clk);
        check_ook_window(23);
        config_apply = 1;
        @(negedge clk); config_apply = 0;
        check_ook_window(-117);
        $display("PASS RX mode, sweep, configuration and frame-mode soft clears");
        $finish;
    end
endmodule
