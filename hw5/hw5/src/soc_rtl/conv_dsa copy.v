`timescale 1ns / 1ps

module conv_dsa #(
    parameter XLEN = 32
)(
    input                 clk_i,
    input                 rst_i,
    input                 en_i,
    input                 we_i,
    input  [XLEN-1 : 0]   addr_i,
    input  [XLEN-1 : 0]   data_i,
    output reg [XLEN-1:0] data_o,
    output reg            ready_o
);

    // =========================================================================
    // 1. Parameters / Registers
    // =========================================================================
    localparam [31:0] ADDR_INPUT_BASE  = 32'hC410_0000;
    localparam [31:0] ADDR_WEIGHT_BASE = 32'hC420_0000;
    localparam [31:0] ADDR_OUTPUT_BASE = 32'hC430_0000;

    reg [XLEN-1:0] reg_ctrl;
    reg [31:0] p_in_depth, p_out_w, p_out_h, p_k_w, p_k_h;
    reg [31:0] p_stride_w, p_stride_h, p_in_pad_w, p_in_ch_size;

    // FSM States
    localparam [2:0] S_IDLE      = 3'd0;
    localparam [2:0] S_ADDR      = 3'd1; // latch addresses
    localparam [2:0] S_ISSUE     = 3'd2; // issue FP FMA
    localparam [2:0] S_WAITFP    = 3'd3; // wait FP result
    localparam [2:0] S_DONE      = 3'd4;

    reg [2:0]  state;

    reg [31:0] idx_inc, idx_y, idx_x, idx_wy, idx_wx;

    // =========================================================================
    // 2. Memories (inferred RAM)
    // =========================================================================
    reg [31:0] mem_input  [0:784];
    reg [31:0] mem_weight [0:75];
    reg [31:0] mem_output_b0 [0:75];
    reg [31:0] mem_output_b1 [0:75];
    reg [31:0] mem_output_b2 [0:75];
    reg [31:0] mem_output_b3 [0:75];
    reg [31:0] mem_output_b4 [0:75];
    reg [31:0] mem_output_b5 [0:75];
    reg [31:0] mem_output_b6 [0:75];
    reg [31:0] mem_output_b7 [0:75];


    // Registered addresses for synchronous read
    reg [31:0] in_addr_r, in_addr_r1, in_addr_r2, in_addr_r3, in_addr_r4, in_addr_r5, in_addr_r6, in_addr_r7; 
    reg [31:0] w_addr_r, out_addr_r;

    // Synchronous read data regs
    reg [31:0] bram_rdata_in, bram_rdata_in1, bram_rdata_in2, bram_rdata_in3, bram_rdata_in4, bram_rdata_in5, bram_rdata_in6, bram_rdata_in7; 
    reg [31:0] bram_rdata_w;

    // output write port from FSM
    reg we_b0, we_b1, we_b2, we_b3, we_b4, we_b5, we_b6, we_b7;
    reg [31:0] waddr_b0, waddr_b1, waddr_b2, waddr_b3, waddr_b4, waddr_b5, waddr_b6, waddr_b7;
    reg [31:0] wdata_b0, wdata_b1, wdata_b2, wdata_b3, wdata_b4, wdata_b5, wdata_b6, wdata_b7;

    // =========================================================================
    // 3. Address calculations (combinational)
    // =========================================================================
    wire [31:0] w_addr_calc;
    wire [31:0] in_y_eff, in_x_eff;
    wire [31:0] in_addr_calc, in_addr_calc1, in_addr_calc2, in_addr_calc3, in_addr_calc4, in_addr_calc5, in_addr_calc6, in_addr_calc7;
    wire [31:0] out_addr_calc;

    assign w_addr_calc   = (idx_inc * p_k_h * p_k_w) + (idx_wy * p_k_w) + idx_wx;

    assign in_y_eff      = (idx_y * p_stride_h) + idx_wy;
    assign in_x_eff      = (idx_x * p_stride_w) + idx_wx;

    assign in_addr_calc  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + in_x_eff;
    assign in_addr_calc1  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 1) * p_stride_w) + idx_wx;
    assign in_addr_calc2  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 2) * p_stride_w) + idx_wx;
    assign in_addr_calc3  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 3) * p_stride_w) + idx_wx;
    assign in_addr_calc4  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 4) * p_stride_w) + idx_wx;
    assign in_addr_calc5  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 5) * p_stride_w) + idx_wx;
    assign in_addr_calc6  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 6) * p_stride_w) + idx_wx;
    assign in_addr_calc7  = (idx_inc * p_in_ch_size) + (in_y_eff * p_in_pad_w) + ((idx_x + 7) * p_stride_w) + idx_wx;

    assign out_addr_calc = (idx_y * p_out_w) + idx_x;

    // =========================================================================
    // 4. Input RAM (Port A: bus write, Port B: core read)
    // =========================================================================
    always @(posedge clk_i) begin
        // bus write
        if (en_i && we_i && (addr_i >= ADDR_INPUT_BASE) && (addr_i < ADDR_WEIGHT_BASE)) begin
            mem_input[(addr_i - ADDR_INPUT_BASE) >> 2] <= data_i;
        end
    end

    // =========================================================================
    // 5. Weight RAM (Port A: bus write, Port B: core read)
    // =========================================================================
    always @(posedge clk_i) begin
        if (en_i && we_i && (addr_i >= ADDR_WEIGHT_BASE) && (addr_i < ADDR_OUTPUT_BASE)) begin
            mem_weight[(addr_i - ADDR_WEIGHT_BASE) >> 2] <= data_i;
        end
    end

    always @(*) begin
        bram_rdata_in = mem_input[in_addr_r];
        bram_rdata_in1 = mem_input[in_addr_r1];
        bram_rdata_in2 = mem_input[in_addr_r2];
        bram_rdata_in3 = mem_input[in_addr_r3];
        bram_rdata_in4 = mem_input[in_addr_r4];
        bram_rdata_in5 = mem_input[in_addr_r5];
        bram_rdata_in6 = mem_input[in_addr_r6];
        bram_rdata_in7 = mem_input[in_addr_r7];
        bram_rdata_w = mem_weight[w_addr_r];
    end

    // =========================================================================
    // 6. Output RAM (core write at the end of each output pixel)
    // =========================================================================
    always @(posedge clk_i) begin
        // core write has priority during compute
        if (we_b0) mem_output_b0[waddr_b0] <= wdata_b0;
        if (we_b1) mem_output_b1[waddr_b1] <= wdata_b1;
        if (we_b2) mem_output_b2[waddr_b2] <= wdata_b2;
        if (we_b3) mem_output_b3[waddr_b3] <= wdata_b3;
        if (we_b4) mem_output_b4[waddr_b4] <= wdata_b4;
        if (we_b5) mem_output_b5[waddr_b5] <= wdata_b5;
        if (we_b6) mem_output_b6[waddr_b6] <= wdata_b6;
        if (we_b7) mem_output_b7[waddr_b7] <= wdata_b7;
    end

    // =========================================================================
    // 7. Bus registers read/write
    // =========================================================================
    wire [31:0] out_idx;
    assign out_idx = (addr_i - ADDR_OUTPUT_BASE) >> 2;

    always @(posedge clk_i) begin
        if (rst_i) begin
            reg_ctrl <= 0;
            ready_o  <= 0;
            data_o   <= 0;

            p_in_depth   <= 0;
            p_out_w      <= 0;
            p_out_h      <= 0;
            p_k_w        <= 0;
            p_k_h        <= 0;
            p_stride_w   <= 0;
            p_stride_h   <= 0;
            p_in_pad_w   <= 0;
            p_in_ch_size <= 0;

        end else if (en_i) begin
            ready_o <= 1;

            if (we_i) begin
                // parameters mapped at low address (you can adjust mapping as needed)
                if (addr_i[23:0] == 24'h00)      reg_ctrl     <= data_i;
                else if (addr_i[23:0] == 24'h04) p_in_depth   <= data_i;
                else if (addr_i[23:0] == 24'h08) p_out_w      <= data_i;
                else if (addr_i[23:0] == 24'h0C) p_out_h      <= data_i;
                else if (addr_i[23:0] == 24'h10) p_k_w        <= data_i;
                else if (addr_i[23:0] == 24'h14) p_k_h        <= data_i;
                else if (addr_i[23:0] == 24'h18) p_stride_w   <= data_i;
                else if (addr_i[23:0] == 24'h1C) p_stride_h   <= data_i;
                else if (addr_i[23:0] == 24'h20) p_in_pad_w   <= data_i;
                else if (addr_i[23:0] == 24'h24) p_in_ch_size <= data_i;

            end else begin
                // reads
                if (addr_i[23:0] == 24'h00) data_o <= reg_ctrl;
                else if (addr_i >= ADDR_OUTPUT_BASE) begin
                    case (out_idx[2:0])
                        3'd0: data_o <= mem_output_b0[out_idx >> 3];
                        3'd1: data_o <= mem_output_b1[out_idx >> 3];
                        3'd2: data_o <= mem_output_b2[out_idx >> 3];
                        3'd3: data_o <= mem_output_b3[out_idx >> 3];
                        3'd4: data_o <= mem_output_b4[out_idx >> 3];
                        3'd5: data_o <= mem_output_b5[out_idx >> 3];
                        3'd6: data_o <= mem_output_b6[out_idx >> 3];
                        3'd7: data_o <= mem_output_b7[out_idx >> 3];
                    endcase
                end else begin
                    data_o <= 0;
                end
            end
        end else begin
            ready_o <= 0;
            // auto clear start bit when done (optional)
            if (state == S_DONE) reg_ctrl[0] <= 0;
        end
    end

    // =========================================================================
    // 8. Floating point FMA IP
    // =========================================================================
    reg  fp_valid_in;
    reg  [31:0] fp_a, fp_b, fp_c;
    wire fp_valid_out;
    wire [31:0] fp_result;

    floating_point_0 FP_FMA0 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in),
        .s_axis_a_tdata(fp_a),
        .s_axis_b_tvalid(fp_valid_in),
        .s_axis_b_tdata(fp_b),
        .s_axis_c_tvalid(fp_valid_in),
        .s_axis_c_tdata(fp_c),
        .m_axis_result_tvalid(fp_valid_out),
        .m_axis_result_tdata(fp_result)
    );

    reg        fp_valid_in1;
    reg [31:0] fp_a1, fp_b1, fp_c1;
    wire       fp_valid_out1;
    wire [31:0] fp_result1;

    floating_point_0 FP_FMA1 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in1),
        .s_axis_a_tdata(fp_a1),
        .s_axis_b_tvalid(fp_valid_in1),
        .s_axis_b_tdata(fp_b1),
        .s_axis_c_tvalid(fp_valid_in1),
        .s_axis_c_tdata(fp_c1),
        .m_axis_result_tvalid(fp_valid_out1),
        .m_axis_result_tdata(fp_result1)
    );

    reg        fp_valid_in2;
    reg [31:0] fp_a2, fp_b2, fp_c2;
    wire       fp_valid_out2;
    wire [31:0] fp_result2;

    floating_point_0 FP_FMA2 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in2),
        .s_axis_a_tdata(fp_a2),
        .s_axis_b_tvalid(fp_valid_in2),
        .s_axis_b_tdata(fp_b2),
        .s_axis_c_tvalid(fp_valid_in2),
        .s_axis_c_tdata(fp_c2),
        .m_axis_result_tvalid(fp_valid_out2),
        .m_axis_result_tdata(fp_result2)
    );

    reg        fp_valid_in3;
    reg [31:0] fp_a3, fp_b3, fp_c3;
    wire       fp_valid_out3;
    wire [31:0] fp_result3;

    floating_point_0 FP_FMA3 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in3),
        .s_axis_a_tdata(fp_a3),
        .s_axis_b_tvalid(fp_valid_in3),
        .s_axis_b_tdata(fp_b3),
        .s_axis_c_tvalid(fp_valid_in3),
        .s_axis_c_tdata(fp_c3),
        .m_axis_result_tvalid(fp_valid_out3),
        .m_axis_result_tdata(fp_result3)
    );

    reg        fp_valid_in4;
    reg [31:0] fp_a4, fp_b4, fp_c4;
    wire       fp_valid_out4;
    wire [31:0] fp_result4;

    floating_point_0 FP_FMA4 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in4),
        .s_axis_a_tdata(fp_a4),
        .s_axis_b_tvalid(fp_valid_in4),
        .s_axis_b_tdata(fp_b4),
        .s_axis_c_tvalid(fp_valid_in4),
        .s_axis_c_tdata(fp_c4),
        .m_axis_result_tvalid(fp_valid_out4),
        .m_axis_result_tdata(fp_result4)
    );

    reg        fp_valid_in5;
    reg [31:0] fp_a5, fp_b5, fp_c5;
    wire       fp_valid_out5;
    wire [31:0] fp_result5;

    floating_point_0 FP_FMA5 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in5),
        .s_axis_a_tdata(fp_a5),
        .s_axis_b_tvalid(fp_valid_in5),
        .s_axis_b_tdata(fp_b5),
        .s_axis_c_tvalid(fp_valid_in5),
        .s_axis_c_tdata(fp_c5),
        .m_axis_result_tvalid(fp_valid_out5),
        .m_axis_result_tdata(fp_result5)
    );

    reg        fp_valid_in6;
    reg [31:0] fp_a6, fp_b6, fp_c6;
    wire       fp_valid_out6;
    wire [31:0] fp_result6;

    floating_point_0 FP_FMA6 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in6),
        .s_axis_a_tdata(fp_a6),
        .s_axis_b_tvalid(fp_valid_in6),
        .s_axis_b_tdata(fp_b6),
        .s_axis_c_tvalid(fp_valid_in6),
        .s_axis_c_tdata(fp_c6),
        .m_axis_result_tvalid(fp_valid_out6),
        .m_axis_result_tdata(fp_result6)
    );

    reg        fp_valid_in7;
    reg [31:0] fp_a7, fp_b7, fp_c7;
    wire       fp_valid_out7;
    wire [31:0] fp_result7;

    floating_point_0 FP_FMA7 (
        .aclk(clk_i),
        .s_axis_a_tvalid(fp_valid_in7),
        .s_axis_a_tdata(fp_a7),
        .s_axis_b_tvalid(fp_valid_in7),
        .s_axis_b_tdata(fp_b7),
        .s_axis_c_tvalid(fp_valid_in7),
        .s_axis_c_tdata(fp_c7),
        .m_axis_result_tvalid(fp_valid_out7),
        .m_axis_result_tdata(fp_result7)
    );

    // =========================================================================
    // 9. Convolution FSM (correct sync-RAM + correct accumulation)
    // =========================================================================
    reg [31:0] acc0, acc1, acc2, acc3, acc4, acc5, acc6, acc7;

    wire is_first_term;
    wire is_last_term;

    assign is_first_term = (idx_inc == 0) && (idx_wy == 0) && (idx_wx == 0);
    assign is_last_term  = (idx_inc == (p_in_depth - 1)) &&
                           (idx_wy  == (p_k_h     - 1)) &&
                           (idx_wx  == (p_k_w     - 1));

    always @(posedge clk_i) begin
        // defaults
        we_b0     <= 0;
        waddr_b0  <= 0;
        wdata_b0  <= 0;
        we_b1     <= 0;
        waddr_b1  <= 0;
        wdata_b1  <= 0;
        we_b2     <= 0;
        waddr_b2  <= 0;
        wdata_b2  <= 0;
        we_b3     <= 0;
        waddr_b3  <= 0;
        wdata_b3  <= 0;
        we_b4     <= 0;
        waddr_b4  <= 0;
        wdata_b4  <= 0;
        we_b5     <= 0;
        waddr_b5  <= 0;
        wdata_b5  <= 0;
        we_b6     <= 0;
        waddr_b6  <= 0;
        wdata_b6  <= 0;
        we_b7     <= 0;
        waddr_b7  <= 0;
        wdata_b7  <= 0;
        fp_valid_in    <= 0;
        fp_valid_in1    <= 0;
        fp_valid_in2    <= 0;
        fp_valid_in3    <= 0;
        fp_valid_in4    <= 0;
        fp_valid_in5    <= 0;
        fp_valid_in6    <= 0;
        fp_valid_in7    <= 0;

        if (rst_i) begin
            state   <= S_IDLE;
            idx_inc <= 0; idx_y <= 0; idx_x <= 0; idx_wy <= 0; idx_wx <= 0;
            in_addr_r  <= 0;
            in_addr_r1  <= 0;
            in_addr_r2  <= 0;
            in_addr_r3  <= 0;
            in_addr_r4  <= 0;
            in_addr_r5  <= 0;
            in_addr_r6  <= 0;
            in_addr_r7  <= 0;
            w_addr_r   <= 0;
            out_addr_r <= 0;
            acc0 <= 0;
            acc1 <= 0;
            acc2 <= 0;
            acc3 <= 0;
            acc4 <= 0;
            acc5 <= 0;
            acc6 <= 0;
            acc7 <= 0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (reg_ctrl[0]) begin
                        idx_inc <= 0; idx_y <= 0; idx_x <= 0; idx_wy <= 0; idx_wx <= 0;
                        acc0 <= 0;
                        acc1 <= 0;
                        acc2 <= 0;
                        acc3 <= 0;
                        acc4 <= 0;
                        acc5 <= 0;
                        acc6 <= 0;
                        acc7 <= 0;
                        state <= S_ADDR;
                    end
                end

                S_ADDR: begin
                    // latch addresses for sync RAM read
                    in_addr_r  <= in_addr_calc;
                    in_addr_r1  <= in_addr_calc1;
                    in_addr_r2  <= in_addr_calc2;
                    in_addr_r3  <= in_addr_calc3;
                    in_addr_r4  <= in_addr_calc4;
                    in_addr_r5  <= in_addr_calc5;
                    in_addr_r6  <= in_addr_calc6;
                    in_addr_r7  <= in_addr_calc7;
                    w_addr_r   <= w_addr_calc;
                    out_addr_r <= out_addr_calc;

                    // initialize accumulator at the beginning of each output element
                    if (is_first_term) begin
                        acc0 <= 0;
                        acc1 <= 0;
                        acc2 <= 0;
                        acc3 <= 0;
                        acc4 <= 0;
                        acc5 <= 0;
                        acc6 <= 0;
                        acc7 <= 0;
                    end

                    state <= S_ISSUE;
                end

                S_ISSUE: begin
                    // issue FMA: acc = w * in + acc
                    fp_a <= bram_rdata_w;
                    fp_b <= bram_rdata_in;
                    fp_c <= acc0;
                    fp_valid_in <= 1;

                    fp_a1 <= bram_rdata_w;
                    fp_b1 <= bram_rdata_in1;
                    fp_c1 <= acc1;
                    fp_valid_in1 <= (idx_x + 1 < p_out_w);

                    fp_a2 <= bram_rdata_w;
                    fp_b2 <= bram_rdata_in2;
                    fp_c2 <= acc2;
                    fp_valid_in2 <= (idx_x + 2 < p_out_w);

                    fp_a3 <= bram_rdata_w;
                    fp_b3 <= bram_rdata_in3;
                    fp_c3 <= acc3;
                    fp_valid_in3 <= (idx_x + 3 < p_out_w);

                    fp_a4 <= bram_rdata_w;
                    fp_b4 <= bram_rdata_in4;
                    fp_c4 <= acc4;
                    fp_valid_in4 <= (idx_x + 4 < p_out_w);

                    fp_a5 <= bram_rdata_w;
                    fp_b5 <= bram_rdata_in5;
                    fp_c5 <= acc5;
                    fp_valid_in5 <= (idx_x + 5 < p_out_w);

                    fp_a6 <= bram_rdata_w;
                    fp_b6 <= bram_rdata_in6;
                    fp_c6 <= acc6;
                    fp_valid_in6 <= (idx_x + 6 < p_out_w);

                    fp_a7 <= bram_rdata_w;
                    fp_b7 <= bram_rdata_in7;
                    fp_c7 <= acc7;
                    fp_valid_in7 <= (idx_x + 7 < p_out_w);

                    state <= S_WAITFP;
                end

                S_WAITFP: begin
                    if (fp_valid_out) begin
                        // update accumulator
                        acc0 <= fp_result;
                        acc1 <= fp_result1;
                        acc2 <= fp_result2;
                        acc3 <= fp_result3;
                        acc4 <= fp_result4;
                        acc5 <= fp_result5;
                        acc6 <= fp_result6;
                        acc7 <= fp_result7;

                        // if this was the last term for the current output pixel, write back once
                        if (is_last_term) begin
                            we_b0     <= 1;
                            waddr_b0  <= out_addr_r >> 3;
                            wdata_b0  <= fp_result;

                            if (idx_x + 1 < p_out_w) begin 
                                we_b1     <= 1;
                                waddr_b1  <= (out_addr_r + 1) >> 3;
                                wdata_b1  <= fp_result1;
                            end
                            if (idx_x + 2 < p_out_w) begin 
                                we_b2     <= 1;
                                waddr_b2  <= (out_addr_r + 2) >> 3;
                                wdata_b2  <= fp_result2;
                            end
                            if (idx_x + 3 < p_out_w) begin 
                                we_b3     <= 1;
                                waddr_b3  <= (out_addr_r + 3) >> 3;
                                wdata_b3  <= fp_result3;
                            end
                            if (idx_x + 4 < p_out_w) begin 
                                we_b4     <= 1;
                                waddr_b4  <= (out_addr_r + 4) >> 3;
                                wdata_b4  <= fp_result4;
                            end
                            if (idx_x + 5 < p_out_w) begin 
                                we_b5     <= 1;
                                waddr_b5  <= (out_addr_r + 5) >> 3;
                                wdata_b5  <= fp_result5;
                            end
                            if (idx_x + 6 < p_out_w) begin 
                                we_b6     <= 1;
                                waddr_b6  <= (out_addr_r + 6) >> 3;
                                wdata_b6  <= fp_result6;
                            end
                            if (idx_x + 7 < p_out_w) begin 
                                we_b7     <= 1;
                                waddr_b7  <= (out_addr_r + 7) >> 3;
                                wdata_b7  <= fp_result7;
                            end

                        end

                        // advance indices (ONLY after result is captured)
                        if (idx_wx < (p_k_w - 1)) begin
                            idx_wx <= idx_wx + 1;
                            state  <= S_ADDR;
                        end else begin
                            idx_wx <= 0;
                            if (idx_wy < (p_k_h - 1)) begin
                                idx_wy <= idx_wy + 1;
                                state  <= S_ADDR;
                            end else begin
                                idx_wy <= 0;
                                if (idx_inc < (p_in_depth - 1)) begin
                                    idx_inc <= idx_inc + 1;
                                    state   <= S_ADDR;
                                end else begin
                                    idx_inc <= 0;
                                    if (idx_x < (p_out_w - 1)) begin
                                        idx_x <= idx_x + 8;
                                        state <= S_ADDR;
                                    end else begin
                                        idx_x <= 0;
                                        if (idx_y < (p_out_h - 1)) begin
                                            idx_y <= idx_y + 1;
                                            state <= S_ADDR;
                                        end else begin
                                            state <= S_DONE;
                                        end
                                    end
                                end
                            end
                        end
                    end
                end

                S_DONE: begin
                    
                    state <= S_IDLE;
                end

                default: begin
                    state <= S_IDLE;
                end
            endcase
        end
    end

endmodule
