`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 10/02/2025 11:00:05 PM
// Design Name: 
// Module Name: runtime_profiler
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////


module runtime_profiler #(
    parameter integer XLEN = 32
)(
    input                    clk_i,
    input                    rst_i,
    input  [XLEN-1 : 0]      pc_i,
    input                    branch_event_valid_i,
    // Branch profiling hooks (aligned with the retiring branch in EXE/MEM stage)
    // from Execute
    input                    branch_is_cond_i,
    input                    branch_is_jal_i,
    input                    branch_pred_hit_i,
    input                    branch_pred_taken_i,
    input                    branch_taken_i,
    input                    branch_mispredicted_i
);
    localparam integer BR_TYPES = 2;
    localparam integer BR_COND  = 0;
    localparam integer BR_JAL   = 1;

    reg [63:0] branch_total[0:BR_TYPES-1];
    reg [63:0] branch_taken_total[0:BR_TYPES-1];
    reg [63:0] branch_bpu_lookup[0:BR_TYPES-1];
    reg [63:0] branch_bpu_correct[0:BR_TYPES-1];
    reg [63:0] branch_bpu_mispredict[0:BR_TYPES-1];
    reg [63:0] branch_bpu_no_entry[0:BR_TYPES-1];
    reg [63:0] branch_bpu_pred_taken[0:BR_TYPES-1];
    reg [XLEN-1:0] elf_start;
    reg [XLEN-1:0] elf_end;
    //reg [XLEN-1:0] pc_i_prev;

    (* mark_debug = "true" *) wire [63:0]    dbg_cond_total          = branch_total[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_taken_total    = branch_taken_total[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_bpu_lookup     = branch_bpu_lookup[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_bpu_correct    = branch_bpu_correct[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_bpu_mispredict = branch_bpu_mispredict[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_bpu_no_entry   = branch_bpu_no_entry[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_cond_bpu_pred_taken = branch_bpu_pred_taken[BR_COND];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_total           = branch_total[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_taken_total     = branch_taken_total[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_bpu_lookup      = branch_bpu_lookup[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_bpu_correct     = branch_bpu_correct[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_bpu_mispredict  = branch_bpu_mispredict[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_bpu_no_entry    = branch_bpu_no_entry[BR_JAL];
    (* mark_debug = "true" *) wire [63:0]    dbg_jal_bpu_pred_taken  = branch_bpu_pred_taken[BR_JAL];

    function integer branch_type_idx;
        input cond_branch;
        input jal_branch;
        begin
            if (jal_branch)
                branch_type_idx = BR_JAL;
            else
                branch_type_idx = BR_COND;
        end
    endfunction

    integer b;
    initial begin
        elf_start = 32'h0000_1000;
        elf_end = 32'h0000_1000+32'h0000_6110;
        for (b = 0; b < BR_TYPES; b = b + 1) begin
            branch_total[b]         = 0;
            branch_taken_total[b]   = 0;
            branch_bpu_lookup[b]    = 0;
            branch_bpu_correct[b]   = 0;
            branch_bpu_mispredict[b] = 0;
            branch_bpu_no_entry[b]  = 0;
            branch_bpu_pred_taken[b] = 0;
        end
    end

    integer br_idx;
    always @(posedge clk_i) begin
        if (rst_i) begin
            for (b = 0; b < BR_TYPES; b = b + 1) begin
                branch_total[b]         <= 0;
                branch_taken_total[b]   <= 0;
                branch_bpu_lookup[b]    <= 0;
                branch_bpu_correct[b]   <= 0;
                branch_bpu_mispredict[b] <= 0;
                branch_bpu_no_entry[b]  <= 0;
                branch_bpu_pred_taken[b] <= 0;
            end
        end else begin
            //pc_i_prev <= pc_i;
            if (branch_event_valid_i && pc_i >= elf_start && pc_i < elf_end && (branch_is_cond_i | branch_is_jal_i)) begin
                br_idx = branch_type_idx(branch_is_cond_i, branch_is_jal_i);
                branch_total[br_idx]       <= branch_total[br_idx] + 1;
                if (branch_taken_i)
                    branch_taken_total[br_idx] <= branch_taken_total[br_idx] + 1;

                if (branch_pred_hit_i) begin
                    branch_bpu_lookup[br_idx] <= branch_bpu_lookup[br_idx] + 1;
                    if (branch_pred_taken_i)
                        branch_bpu_pred_taken[br_idx] <= branch_bpu_pred_taken[br_idx] + 1;

                    if (branch_mispredicted_i)
                        branch_bpu_mispredict[br_idx] <= branch_bpu_mispredict[br_idx] + 1;
                    else
                        branch_bpu_correct[br_idx] <= branch_bpu_correct[br_idx] + 1;
                end else begin
                    branch_bpu_no_entry[br_idx] <= branch_bpu_no_entry[br_idx] + 1;
                end
            end
        end
    end

    task dump_report;
        integer k;
        reg [63:0] btotal;
        reg [63:0] btaken;
        reg [63:0] blookup;
        reg [63:0] bhit;
        reg [63:0] bmiss;
        reg [63:0] bcold;
        reg [63:0] bpred_taken;
        reg [63:0] bpred_not;
        real hit_ratio;
        real miss_ratio;
        real cover_ratio;
        real taken_ratio;
        real pred_taken_ratio;
        real pred_not_ratio;
        reg [8*12-1:0] br_name;
        begin
            $display("\n[profiler] Analyze the branch statistics of CoreMark");
            for (k = 0; k < BR_TYPES; k = k + 1) begin
                case (k)
                    BR_COND: br_name = "conditional";
                    BR_JAL:  br_name = "jal";
                endcase

                btotal      = branch_total[k];
                btaken      = branch_taken_total[k];
                blookup     = branch_bpu_lookup[k];
                bhit        = branch_bpu_correct[k];
                bmiss       = branch_bpu_mispredict[k];
                bcold       = branch_bpu_no_entry[k];
                bpred_taken = branch_bpu_pred_taken[k];
                bpred_not   = blookup - bpred_taken;

                hit_ratio        = (blookup > 0) ? (100.0 * bhit / blookup) : 0.0;
                miss_ratio       = (blookup > 0) ? (100.0 * bmiss / blookup) : 0.0;
                cover_ratio      = (btotal  > 0) ? (100.0 * blookup / btotal)  : 0.0;
                taken_ratio      = (btotal  > 0) ? (100.0 * btaken  / btotal)  : 0.0;
                pred_taken_ratio = (blookup > 0) ? (100.0 * bpred_taken / blookup) : 0.0;
                pred_not_ratio   = (blookup > 0) ? (100.0 * bpred_not   / blookup) : 0.0;

                $display("[profiler] %0s branches: total=%0d, taken=%0d (%0.2f%%)", br_name, btotal, btaken, taken_ratio);
                $display("           predictor coverage=%0d (%0.2f%%), cold-miss=%0d", blookup, cover_ratio, bcold);
                $display("           hits=%0d, misses=%0d, hit_rate=%0.2f%%, miss_rate=%0.2f%%", bhit, bmiss, hit_ratio, miss_ratio);
                $display("           predicted taken=%0d (%0.2f%%), predicted not taken=%0d (%0.2f%%)",
                         bpred_taken, pred_taken_ratio, bpred_not, pred_not_ratio);
            end
            $display("[profiler] ------------------------------------\n");
        end
    endtask

endmodule
