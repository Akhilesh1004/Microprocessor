`timescale 1ns / 1ps
// =============================================================================
//  Program : bpu_tage_4table.v
//  Author  : ChatGPT (TAGE integration for Aquila BPU)
//  Date    : Oct/26/2025
// -----------------------------------------------------------------------------
//  Description:
//  Four-table TAGE predictor + original bimodal base predictor, pure Verilog.
//  - Vivado-synthesizable (uses only $clog2; no SystemVerilog constructs)
//  - BTB/Tag RAM kept as original (distri_ram with {target, tag=PC}).
//  - 4 tagged tables (T1..T4) each with {ctr[1:0], tag[TAGW-1:0], u[1:0]}.
//  - Provider = longest-history matching table; Alternate = next lower or base.
//  - use_alt = (provider.u == 0) || (provider.ctr is weak).
//  - Allocation on mispredict into longer tables whose u==0.
// -----------------------------------------------------------------------------
`include "aquila_config.vh"

module bpu #( parameter ENTRY_NUM = 128, parameter XLEN = 32 )
(
    // System signals
    input               clk_i,
    input               rst_i,
    input               stall_i,

    // from Program_Counter
    input  [XLEN-1 : 0] pc_i, // Addr of the next instruction to be fetched.

    // from Decode
    input               is_jal_i,
    input               is_cond_branch_i,
    input  [XLEN-1 : 0] dec_pc_i, // Addr of the instr. just processed by decoder.

    // from Execute
    input               exe_is_branch_i,
    input               branch_taken_i,
    input               branch_misprediction_i,
    input  [XLEN-1 : 0] branch_target_addr_i,

    // to Program_Counter
    output              branch_hit_o,
    output              branch_decision_o,
    output [XLEN-1 : 0] branch_target_addr_o
);

// -----------------------------------------------------------------------------
// Parameters and local params
// -----------------------------------------------------------------------------
localparam NBITS = $clog2(ENTRY_NUM);

// 4-table TAGE configuration (power-of-two sizes)
localparam T1_SIZE   = 64;
localparam T1_IDXW = $clog2(T1_SIZE);
localparam T1_TAGW = 10;
localparam T1_HIST = 10;
localparam T2_SIZE   = 128;
localparam T2_IDXW = $clog2(T2_SIZE);
localparam T2_TAGW = 12;
localparam T2_HIST = 32;
localparam T3_SIZE   = 256;
localparam T3_IDXW = $clog2(T3_SIZE);
localparam T3_TAGW = 14;
localparam T3_HIST = 64;
localparam T4_SIZE   = 512;
localparam T4_IDXW = $clog2(T4_SIZE);  
localparam T4_TAGW = 16; 
localparam T4_HIST = 128;

localparam U_BITS = 2;   // useful counter bits
localparam C_BITS = 2;   // prediction counter bits (00 SN, 01 WN, 10 WT, 11 ST)

localparam MAX_HIST = T4_HIST; // global history length used

// ===========================================================================
// Base predictor (bimodal) as in original design
// ===========================================================================
wire [NBITS-1 : 0]      read_addr;
wire [NBITS-1 : 0]      write_addr;
wire [XLEN-1 : 0]       branch_inst_tag;
wire                    we;
wire                    is_jal_tag;
reg                     BHT_hit_ff, BHT_hit;

// two-bit saturating counter
reg  [1 : 0]            branch_likelihood[ENTRY_NUM-1 : 0];

// "we" is enabled to add a new entry to the BHT table when
// the decoded branch instruction is not in the BHT.
// CY Hsiang 0220_2020: added "~stall_i" to "we ="
assign we = ~stall_i & (is_cond_branch_i | is_jal_i) & !BHT_hit;

assign read_addr = pc_i[NBITS+1 : 2];
assign write_addr = dec_pc_i[NBITS+1 : 2];

integer idx;

always @(posedge clk_i) begin
    if (rst_i) begin
        for (idx = 0; idx < ENTRY_NUM; idx = idx + 1)
            branch_likelihood[idx] <= 2'b0;
    end else if (stall_i) begin
        for (idx = 0; idx < ENTRY_NUM; idx = idx + 1)
            branch_likelihood[idx] <= branch_likelihood[idx];
    end else begin
        if (we) begin // Execute the branch instruction for the first time.
            branch_likelihood[write_addr] <= {branch_taken_i, branch_taken_i};
        end else if (exe_is_branch_i) begin
            case (branch_likelihood[write_addr])
                2'b00: branch_likelihood[write_addr] <= branch_taken_i ? 2'b01 : 2'b00; // SN -> WN if taken
                2'b01: branch_likelihood[write_addr] <= branch_taken_i ? 2'b11 : 2'b00; // WN -> ST or SN
                2'b10: branch_likelihood[write_addr] <= branch_taken_i ? 2'b11 : 2'b00; // WT -> ST or SN
                2'b11: branch_likelihood[write_addr] <= branch_taken_i ? 2'b11 : 2'b10; // ST -> ST or WT
            endcase
        end
    end
end

// ===========================================================================
//  Branch History Table (BHT). Here, we use a direct-mapping cache table to
//  store branch history. Each entry of the table contains two fields:
//  the branch_target_addr and the PC of the branch instruction (as the tag).
// ===========================================================================
distri_ram #(.ENTRY_NUM(ENTRY_NUM), .XLEN(XLEN*2 + 1))
BPU_BHT(
    .clk_i(clk_i),
    .we_i(we),
    .write_addr_i(write_addr),
    .read_addr_i(read_addr),
    .data_i({is_jal_i, branch_target_addr_i, dec_pc_i}),
    .data_o({is_jal_tag, branch_target_addr_o, branch_inst_tag})
);

always @ (posedge clk_i) begin
    if (rst_i) begin
        BHT_hit_ff <= 1'b0;
        BHT_hit    <= 1'b0;
    end else if (!stall_i) begin
        BHT_hit_ff <= (branch_inst_tag == pc_i);
        BHT_hit    <= BHT_hit_ff;
    end
end

assign branch_hit_o = (branch_inst_tag == pc_i);
wire force_taken = branch_hit_o && is_jal_tag;

// ===========================================================================
// Global history (outcome-only). Length = MAX_HIST.
// We keep a small pipeline of history snapshots to update with the same
// history used at prediction time. This aligns with the decode/execute latency.
// ===========================================================================
reg [MAX_HIST-1:0] ghist;   // fetch-stage view
reg [15:0] folded_hist_q;

always @(posedge clk_i) begin
    if (rst_i) begin
        ghist   <= {MAX_HIST{1'b0}};
        folded_hist_q <= fold16({MAX_HIST{1'b0}});
    end else if (!stall_i) begin
        // shift in last resolved branch outcome for next predictions
        if (exe_is_branch_i) begin
            ghist <= {ghist[MAX_HIST-2:0], branch_taken_i};
            folded_hist_q <= fold16({ghist[MAX_HIST-2:0], branch_taken_i});
        end else begin
            ghist <= ghist;
            folded_hist_q <= fold16(ghist);
        end
    end
end

// -----------------------------------------------------------------------------
// Helper functions (fixed-width return to keep ranges constant)
// -----------------------------------------------------------------------------
function [15:0] fold16; // XOR-fold MAX_HIST down to 16 bits
    input [MAX_HIST-1:0] h;
    integer i;
    reg [15:0] f;
    begin
        f = 16'h0;
        for (i = 0; i < MAX_HIST; i = i + 1)
            f[i % 16] = f[i % 16] ^ h[i];
        fold16 = f;
    end
endfunction

function is_weak; 
    input [1:0] c; 
    begin 
        is_weak = (c == 2'b01) | (c == 2'b10); 
    end 
endfunction

function [1:0] sat_inc2; 
    input [1:0] c; 
    begin 
        sat_inc2 = (c == 2'b11) ? 2'b11 : c + 2'b01; 
    end 
endfunction

function [1:0] sat_dec2; input [1:0] c; 
    begin 
        sat_dec2 = (c == 2'b00) ? 2'b00 : c - 2'b01; 
    end 
endfunction

function [U_BITS-1:0] sat_u_inc; 
    input [U_BITS-1:0] u; 
    begin 
        sat_u_inc = (&u) ? u : (u + {{(U_BITS-1){1'b0}},1'b1}); 
    end 
endfunction

function [U_BITS-1:0] sat_u_dec; 
    input [U_BITS-1:0] u; 
    begin 
        sat_u_dec = (u == {U_BITS{1'b0}}) ? u : (u - {{(U_BITS-1){1'b0}},1'b1}); 
    end 
endfunction

function [1:0] init_ctr; 
    input outcome; 
    begin 
        init_ctr = outcome ? 2'b10 : 2'b01; 
    end 
endfunction

// -----------------------------------------------------------------------------
// TAGE Tables: T1..T4
// -----------------------------------------------------------------------------
// T1 arrays
reg [C_BITS-1:0]   t1_ctr [0:T1_SIZE-1];
reg [T1_TAGW-1:0]  t1_tag [0:T1_SIZE-1];
reg [U_BITS-1:0]   t1_use [0:T1_SIZE-1];
// T2 arrays
reg [C_BITS-1:0]   t2_ctr [0:T2_SIZE-1];
reg [T2_TAGW-1:0]  t2_tag [0:T2_SIZE-1];
reg [U_BITS-1:0]   t2_use [0:T2_SIZE-1];
// T3 arrays
reg [C_BITS-1:0]   t3_ctr [0:T3_SIZE-1];
reg [T3_TAGW-1:0]  t3_tag [0:T3_SIZE-1];
reg [U_BITS-1:0]   t3_use [0:T3_SIZE-1];
// T4 arrays
reg [C_BITS-1:0]   t4_ctr [0:T4_SIZE-1];
reg [T4_TAGW-1:0]  t4_tag [0:T4_SIZE-1];
reg [U_BITS-1:0]   t4_use [0:T4_SIZE-1];


// -----------------------------------------------------------------------------
// Index & Tag computation (FETCH stage)
// idx = PC ^ folded_hist[IDXW-1:0]
// tag = folded_hist[TAGW-1:0] ^ PC slice
// -----------------------------------------------------------------------------
wire [15:0] h1 = {folded_hist_q[15-3:0], folded_hist_q[15:16-3]};
wire [15:0] h2 = {folded_hist_q[15-5:0], folded_hist_q[15:16-5]};
wire [15:0] h3 = {folded_hist_q[15-7:0], folded_hist_q[15:16-7]};
wire [15:0] h4 = {folded_hist_q[15-11:0], folded_hist_q[15:16-11]};

wire [T1_IDXW-1:0] t1_idx_f = (pc_i[T1_IDXW+1:2] ^ h1[T1_IDXW-1:0]);
wire [T2_IDXW-1:0] t2_idx_f = (pc_i[T2_IDXW+1:2] ^ h2[T2_IDXW-1:0]);
wire [T3_IDXW-1:0] t3_idx_f = (pc_i[T3_IDXW+1:2] ^ h3[T3_IDXW-1:0]);
wire [T4_IDXW-1:0] t4_idx_f = (pc_i[T4_IDXW+1:2] ^ h4[T4_IDXW-1:0]);

wire [T1_TAGW-1:0] t1_tag_f = (h1[T1_TAGW-1:0] ^ pc_i[T1_TAGW+1:2]);
wire [T2_TAGW-1:0] t2_tag_f = (h2[T2_TAGW-1:0] ^ pc_i[T2_TAGW+1:2]);
wire [T3_TAGW-1:0] t3_tag_f = (h3[T3_TAGW-1:0] ^ pc_i[T3_TAGW+1:2]);
wire [T4_TAGW-1:0] t4_tag_f = (h4[T4_TAGW-1:0] ^ pc_i[T4_TAGW+1:2]);

// Combinational read and compare
wire t1_hit_f = (t1_tag[t1_idx_f] == t1_tag_f);
wire t2_hit_f = (t2_tag[t2_idx_f] == t2_tag_f);
wire t3_hit_f = (t3_tag[t3_idx_f] == t3_tag_f);
wire t4_hit_f = (t4_tag[t4_idx_f] == t4_tag_f);

wire [1:0]        t1_ctr_f = t1_ctr[t1_idx_f];
wire [1:0]        t2_ctr_f = t2_ctr[t2_idx_f];
wire [1:0]        t3_ctr_f = t3_ctr[t3_idx_f];
wire [1:0]        t4_ctr_f = t4_ctr[t4_idx_f];
wire [U_BITS-1:0] t1_use_f = t1_use[t1_idx_f];
wire [U_BITS-1:0] t2_use_f = t2_use[t2_idx_f];
wire [U_BITS-1:0] t3_use_f = t3_use[t3_idx_f];
wire [U_BITS-1:0] t4_use_f = t4_use[t4_idx_f];

// Provider/Alternate selection (longest matching wins)
reg        prov_hit_f;
reg  [1:0] prov_ctr_f;
reg  [2:0] prov_table_f; // 0:base, 1:T1, 2:T2, 3:T3, 4:T4
reg [U_BITS-1:0] prov_use_f;

reg        alt_hit_f;
reg  [1:0] alt_ctr_f;
reg  [2:0] alt_table_f; // 0:base, 1..4 tables

always @(*) begin
    // defaults: base
    prov_hit_f   = 1'b0; 
    prov_ctr_f = branch_likelihood[read_addr]; 
    prov_table_f = 3'd0; 
    prov_use_f = {U_BITS{1'b0}};
    alt_hit_f    = 1'b0; 
    alt_ctr_f  = branch_likelihood[read_addr]; 
    alt_table_f  = 3'd0;

    if (t4_hit_f) begin
        prov_hit_f = 1'b1; 
        prov_ctr_f = t4_ctr_f; 
        prov_use_f = t4_use_f; 
        prov_table_f = 3'd4;
        if (t3_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t3_ctr_f; 
            alt_table_f = 3'd3; 
        end else if (t2_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t2_ctr_f; 
            alt_table_f = 3'd2; 
        end else if (t1_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t1_ctr_f; 
            alt_table_f = 3'd1;
        end
    end else if (t3_hit_f) begin
        prov_hit_f = 1'b1; 
        prov_ctr_f = t3_ctr_f; 
        prov_use_f = t3_use_f; 
        prov_table_f = 3'd3;
        if (t2_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t2_ctr_f; 
            alt_table_f = 3'd2; 
        end else if (t1_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t1_ctr_f; 
            alt_table_f = 3'd1; 
        end
    end else if (t2_hit_f) begin
        prov_hit_f = 1'b1; 
        prov_ctr_f = t2_ctr_f; 
        prov_use_f = t2_use_f; 
        prov_table_f = 3'd2;
        if (t1_hit_f) begin 
            alt_hit_f = 1'b1; 
            alt_ctr_f = t1_ctr_f; 
            alt_table_f = 3'd1; 
        end
    end else if (t1_hit_f) begin
        prov_hit_f = 1'b1; 
        prov_ctr_f = t1_ctr_f; 
        prov_use_f = t1_use_f; 
        prov_table_f = 3'd1;
        // alt remains base
    end
end

// Final decision at fetch
wire use_alt_f = (prov_table_f != 3'd0) && 
                ( (prov_use_f == {U_BITS{1'b0}}) || is_weak(prov_ctr_f) ) && 
                (prov_ctr_f[1] != alt_ctr_f[1]);

wire final_pred_f = use_alt_f ? (alt_ctr_f[1]) : (prov_ctr_f[1]);

assign branch_decision_o = force_taken ? 1'b1 : final_pred_f;

// -----------------------------------------------------------------------------
// Latch metadata to Execute stage for update
// -----------------------------------------------------------------------------
reg        final_pred_d, final_pred_x;
reg        use_alt_d, use_alt_x;
reg  [2:0] prov_table_d, prov_table_x;
reg  [2:0] alt_table_d,  alt_table_x;
reg [T1_IDXW-1:0] t1_idx_d, t1_idx_x; 
reg [T1_TAGW-1:0] t1_tag_d, t1_tag_x;
reg [T2_IDXW-1:0] t2_idx_d, t2_idx_x; 
reg [T2_TAGW-1:0] t2_tag_d, t2_tag_x;
reg [T3_IDXW-1:0] t3_idx_d, t3_idx_x; 
reg [T3_TAGW-1:0] t3_tag_d, t3_tag_x;
reg [T4_IDXW-1:0] t4_idx_d, t4_idx_x; 
reg [T4_TAGW-1:0] t4_tag_d, t4_tag_x;

always @(posedge clk_i) begin
    if (rst_i) begin
        final_pred_d <= 1'b0; 
        final_pred_x <= 1'b0;
        use_alt_d <= 1'b0;
        use_alt_x <= 1'b0;
        prov_table_d <= 3'd0; 
        prov_table_x <= 3'd0;
        alt_table_d  <= 3'd0; 
        alt_table_x  <= 3'd0;
        t1_idx_d <= {T1_IDXW{1'b0}}; 
        t1_idx_x <= {T1_IDXW{1'b0}}; 
        t1_tag_d <= {T1_TAGW{1'b0}}; 
        t1_tag_x <= {T1_TAGW{1'b0}};
        t2_idx_d <= {T2_IDXW{1'b0}}; 
        t2_idx_x <= {T2_IDXW{1'b0}}; 
        t2_tag_d <= {T2_TAGW{1'b0}}; 
        t2_tag_x <= {T2_TAGW{1'b0}};
        t3_idx_d <= {T3_IDXW{1'b0}}; 
        t3_idx_x <= {T3_IDXW{1'b0}}; 
        t3_tag_d <= {T3_TAGW{1'b0}}; 
        t3_tag_x <= {T3_TAGW{1'b0}};
        t4_idx_d <= {T4_IDXW{1'b0}}; 
        t4_idx_x <= {T4_IDXW{1'b0}}; 
        t4_tag_d <= {T4_TAGW{1'b0}}; 
        t4_tag_x <= {T4_TAGW{1'b0}};
    end else if (!stall_i) begin
        // decode stage latching
        final_pred_d <= final_pred_f;
        use_alt_d <= use_alt_f;
        prov_table_d <= prov_table_f;
        alt_table_d  <= alt_table_f;
        t1_idx_d <= t1_idx_f; 
        t1_tag_d <= t1_tag_f;
        t2_idx_d <= t2_idx_f; 
        t2_tag_d <= t2_tag_f;
        t3_idx_d <= t3_idx_f; 
        t3_tag_d <= t3_tag_f;
        t4_idx_d <= t4_idx_f; 
        t4_tag_d <= t4_tag_f;

        // execute stage latching
        final_pred_x <= final_pred_d;
        use_alt_x <= use_alt_d;
        prov_table_x <= prov_table_d;
        alt_table_x  <= alt_table_d;
        t1_idx_x <= t1_idx_d; 
        t1_tag_x <= t1_tag_d;
        t2_idx_x <= t2_idx_d; 
        t2_tag_x <= t2_tag_d;
        t3_idx_x <= t3_idx_d; 
        t3_tag_x <= t3_tag_d;
        t4_idx_x <= t4_idx_d; 
        t4_tag_x <= t4_tag_d;
    end
end

// -----------------------------------------------------------------------------
// UPDATE (Execute stage): ctr/u updates and allocation on mispredict
// -----------------------------------------------------------------------------
wire outcome_x = branch_taken_i;
wire pred_x    = final_pred_x;
wire mispred_x = exe_is_branch_i & (pred_x ^ outcome_x);
reg [11:0] age_cnt; // trigger counter
reg [11:0]  lfsr;
wire feedback = lfsr[11] ^ lfsr[10] ^ lfsr[9] ^ lfsr[8] ^ lfsr[7] ^ lfsr[6];

integer i1,i2,i3,i4;

always @(posedge clk_i) begin
    if (rst_i) begin
        age_cnt <= 0;
        lfsr <= 12'hACE;
        for (i1 = 0; i1 < T1_SIZE; i1 = i1 + 1) begin
            t1_ctr[i1] <= 2'b01; 
            t1_tag[i1] <= {T1_TAGW{1'b0}}; 
            t1_use[i1] <= {U_BITS{1'b0}};
        end
        for (i2 = 0; i2 < T2_SIZE; i2 = i2 + 1) begin
            t2_ctr[i2] <= 2'b01; 
            t2_tag[i2] <= {T2_TAGW{1'b0}}; 
            t2_use[i2] <= {U_BITS{1'b0}};
        end
        for (i3 = 0; i3 < T3_SIZE; i3 = i3 + 1) begin
            t3_ctr[i3] <= 2'b01; 
            t3_tag[i3] <= {T3_TAGW{1'b0}};
            t3_use[i3] <= {U_BITS{1'b0}};
        end
        for (i4 = 0; i4 < T4_SIZE; i4 = i4 + 1) begin
            t4_ctr[i4] <= 2'b01; 
            t4_tag[i4] <= {T4_TAGW{1'b0}}; 
            t4_use[i4] <= {U_BITS{1'b0}};
        end
    end else if (!stall_i) begin
        // Update provider/base counter
        if (exe_is_branch_i) begin
            // -------------------------------------------------------------
            // 1. Update the counter & Update provider’s usefulness (u-bit)
            // -------------------------------------------------------------
            // Provider made prediction
            case (prov_table_x)
                3'd1: begin // T1 provider
                    t1_ctr[t1_idx_x] <= outcome_x ? sat_inc2(t1_ctr[t1_idx_x]) : sat_dec2(t1_ctr[t1_idx_x]);
                    if (alt_table_x != 3'd0 && !(use_alt_x ^ mispred_x)) t1_use[t1_idx_x] <= sat_u_inc(t1_use[t1_idx_x]);
                    else if (use_alt_x ^ mispred_x) t1_use[t1_idx_x] <= sat_u_dec(t1_use[t1_idx_x]);
                end
                3'd2: begin // T2 provider
                    t2_ctr[t2_idx_x] <= outcome_x ? sat_inc2(t2_ctr[t2_idx_x]) : sat_dec2(t2_ctr[t2_idx_x]);
                    if (alt_table_x != 3'd0 && !(use_alt_x ^ mispred_x)) t2_use[t2_idx_x] <= sat_u_inc(t2_use[t2_idx_x]);
                    else if (use_alt_x ^ mispred_x) t2_use[t2_idx_x] <= sat_u_dec(t2_use[t2_idx_x]);
                end
                3'd3: begin // T3 provider
                    t3_ctr[t3_idx_x] <= outcome_x ? sat_inc2(t3_ctr[t3_idx_x]) : sat_dec2(t3_ctr[t3_idx_x]);
                    if (alt_table_x != 3'd0 && !(use_alt_x ^ mispred_x)) t3_use[t3_idx_x] <= sat_u_inc(t3_use[t3_idx_x]);
                    else if (use_alt_x ^ mispred_x) t3_use[t3_idx_x] <= sat_u_dec(t3_use[t3_idx_x]);
                end
                3'd4: begin // T4 provider
                    t4_ctr[t4_idx_x] <= outcome_x ? sat_inc2(t4_ctr[t4_idx_x]) : sat_dec2(t4_ctr[t4_idx_x]);
                    if (alt_table_x != 3'd0 && !(use_alt_x ^ mispred_x)) t4_use[t4_idx_x] <= sat_u_inc(t4_use[t4_idx_x]);
                    else if (use_alt_x ^ mispred_x) t4_use[t4_idx_x] <= sat_u_dec(t4_use[t4_idx_x]);
                end
            endcase
            if(use_alt_x) begin
                // Alternate made prediction
                case (alt_table_x)
                    3'd1: t1_ctr[t1_idx_x] <= outcome_x ? sat_inc2(t1_ctr[t1_idx_x]) : sat_dec2(t1_ctr[t1_idx_x]);
                    3'd2: t2_ctr[t2_idx_x] <= outcome_x ? sat_inc2(t2_ctr[t2_idx_x]) : sat_dec2(t2_ctr[t2_idx_x]);
                    3'd3: t3_ctr[t3_idx_x] <= outcome_x ? sat_inc2(t3_ctr[t3_idx_x]) : sat_dec2(t3_ctr[t3_idx_x]);
                    3'd4: t4_ctr[t4_idx_x] <= outcome_x ? sat_inc2(t4_ctr[t4_idx_x]) : sat_dec2(t4_ctr[t4_idx_x]);
                endcase
            end

            // -------------------------------------------------------------
            // 2. Allocation (on mispredict): from provider+1 upward
            // -------------------------------------------------------------
            if (mispred_x) begin
                // Try from provider+1 upward
                if (prov_table_x < 3'd1 && (t1_use[t1_idx_x] == {U_BITS{1'b0}})) begin
                    t1_tag[t1_idx_x] <= t1_tag_x; 
                    t1_ctr[t1_idx_x] <= init_ctr(outcome_x); 
                    t1_use[t1_idx_x] <= {U_BITS{1'b0}};
                end
                if (prov_table_x < 3'd2 && (t2_use[t2_idx_x] == {U_BITS{1'b0}})) begin
                    t2_tag[t2_idx_x] <= t2_tag_x; 
                    t2_ctr[t2_idx_x] <= init_ctr(outcome_x); 
                    t2_use[t2_idx_x] <= {U_BITS{1'b0}};
                end
                if (prov_table_x < 3'd3 && (t3_use[t3_idx_x] == {U_BITS{1'b0}})) begin
                    t3_tag[t3_idx_x] <= t3_tag_x; 
                    t3_ctr[t3_idx_x] <= init_ctr(outcome_x); 
                    t3_use[t3_idx_x] <= {U_BITS{1'b0}};
                end
                if (prov_table_x < 3'd4 && (t4_use[t4_idx_x] == {U_BITS{1'b0}})) begin
                    t4_tag[t4_idx_x] <= t4_tag_x; 
                    t4_ctr[t4_idx_x] <= init_ctr(outcome_x); 
                    t4_use[t4_idx_x] <= {U_BITS{1'b0}};
                end
            end
        end
        // -------------------------------------------------------------
        // 3. Useful-bit Aging (low fanout random decay)
        // -------------------------------------------------------------
        age_cnt <= age_cnt + 1'b1;
        lfsr <= {lfsr[10:0], feedback};
        if (age_cnt[6:0] == 7'b0 && t1_use[lfsr[T1_IDXW-1:0]] != 0) begin
            t1_use[lfsr[T1_IDXW-1:0]] <= t1_use[lfsr[T1_IDXW-1:0]] - 1;
        end
        if (age_cnt[7:0] == 8'b0 && t2_use[lfsr[T2_IDXW-1:0]] != 0) begin
            t2_use[lfsr[T2_IDXW-1:0]] <= t2_use[lfsr[T2_IDXW-1:0]] - 1;
        end
        if (age_cnt[8:0] == 9'b0 && t3_use[lfsr[T3_IDXW-1:0]] != 0) begin
            t3_use[lfsr[T3_IDXW-1:0]] <= t3_use[lfsr[T3_IDXW-1:0]] - 1;
        end
        if (age_cnt[9:0] == 10'b0 && t4_use[lfsr[T4_IDXW-1:0]] != 0) begin
            t4_use[lfsr[T4_IDXW-1:0]] <= t4_use[lfsr[T4_IDXW-1:0]] - 1;
        end
    end
end

endmodule