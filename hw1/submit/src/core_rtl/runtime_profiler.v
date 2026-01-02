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
    // PC context and qualifiers from the core
    input                    pc_valid_i,       // 1 when a PC context is valid to attribute cycles
    input      [XLEN-1:0]    pc_i,             // PC of the head-of-line instruction (nxt_unwb_PC)
    input                    memory_cycle_i    // 1 when this cycle is classified as a memory cycle
);
    // -------------------------------
    // Symbol table storage
    // -------------------------------
    reg [XLEN-1:0] func_start [0:5-1];
    reg [XLEN-1:0] func_end   [0:5-1];
    reg [XLEN-1:0] elf_start;
    reg [XLEN-1:0] elf_end;
    reg [8*32-1:0] func_name [0:5-1];
    // -------------------------------
    // Counters
    // -------------------------------
    reg count;
    reg [63:0] total_cycles;
    reg [63:0] func_total_cycles [0:5-1];
    reg [63:0] func_mem_cycles   [0:5-1];
    (* mark_debug = "true" *) wire [63:0] dbg_total_cycles   = total_cycles;
    (* mark_debug = "true" *) wire [63:0] dbg_func0_total    = func_total_cycles[0];
    (* mark_debug = "true" *) wire [63:0] dbg_func0_mem      = func_mem_cycles[0];
    (* mark_debug = "true" *) wire [63:0] dbg_func1_total    = func_total_cycles[1];
    (* mark_debug = "true" *) wire [63:0] dbg_func1_mem      = func_mem_cycles[1];
    (* mark_debug = "true" *) wire [63:0] dbg_func2_total    = func_total_cycles[2];
    (* mark_debug = "true" *) wire [63:0] dbg_func2_mem      = func_mem_cycles[2];
    (* mark_debug = "true" *) wire [63:0] dbg_func3_total    = func_total_cycles[3];
    (* mark_debug = "true" *) wire [63:0] dbg_func3_mem      = func_mem_cycles[3];
    (* mark_debug = "true" *) wire [63:0] dbg_func4_total    = func_total_cycles[4];
    (* mark_debug = "true" *) wire [63:0] dbg_func4_mem      = func_mem_cycles[4];
    // -------------------------------
    // Helper: find function index for a PC
    // -------------------------------
    function integer pc_to_func_idx;
        input [XLEN-1:0] pc;
        integer idx;
        begin
            pc_to_func_idx = -1;
            for (idx = 0; idx < 5; idx = idx + 1) begin
                if (pc >= func_start[idx] && pc < func_end[idx]) begin
                    pc_to_func_idx = idx;
                end
            end
        end
    endfunction
    // -------------------------------
    // Initialization: load symbols (inline 5-entry table per request)
    // -------------------------------
    integer i;
    initial begin : load_symbols
        // defaults
        total_cycles = 0;
        count = 0;
        for (i = 0; i < 5; i = i + 1) begin
            func_total_cycles[i] = 0;
            func_mem_cycles[i]   = 0;
            func_start[i]        = {XLEN{1'b0}};
            func_end[i]          = {XLEN{1'b0}};
            func_name[i]         = "";
        end
        elf_start = 32'h0000_1000;
        elf_end = 32'h0000_1000+32'h0000_6110;
        // Fixed 5 function ranges
        // Function 0
        func_start[0] = 32'h0000_1f10; func_end[0] = 32'h0000_1f10+32'h0000_004c; func_name[0] = "core_list_find";
        // Function 1
        func_start[1] = 32'h0000_1f5c; func_end[1] = 32'h0000_1f5c+32'h0000_0024; func_name[1] = "core_list_reverse";
        // Function 2
        func_start[2] = 32'h0000_28b8; func_end[2] = 32'h0000_28b8+32'h0000_00b4; func_name[2] = "matrix_mul_matrix_bitextract";
        // Function 3
        func_start[3] = 32'h0000_2818; func_end[3] = 32'h0000_2818+32'h0000_00a0; func_name[3] = "matrix_mul_matrix";
        // Function 4
        func_start[4] = 32'h0000_1adc; func_end[4] = 32'h0000_1adc+32'h0000_130; func_name[4] = "crcu8";

        $display("[profiler] Loaded 5 inline function ranges.");
    end
    // -------------------------------
    // Per-cycle accounting
    // -------------------------------
    integer idx;
    always @(posedge clk_i) begin
        if (rst_i) begin
            total_cycles <= 0;
            count <= 0;
            for (i = 0; i < 5; i = i + 1) begin
                func_total_cycles[i] <= 0;
                func_mem_cycles[i]   <= 0;
            end
        end else if (pc_valid_i) begin
            idx = pc_to_func_idx(pc_i);
            if (pc_i == 32'h0000_12c4) 
                count = 1;
            if (pc_i == 32'h0000_12d0) 
                count = 0;
            //if (pc_i >= elf_start && pc_i < elf_end)
            total_cycles <= total_cycles + count;
            if (idx >= 0) begin
                func_total_cycles[idx] <= func_total_cycles[idx] + count;
                if (memory_cycle_i)
                    func_mem_cycles[idx] <= func_mem_cycles[idx] + count;
            end
        end
    end
    // -------------------------------
    // Reporting task: print top-five hotspots
    // -------------------------------
    task dump_report;
        integer k, j, sel;
        integer fidx;
        reg [63:0] ftotal;
        reg [63:0] fmem;
        reg [63:0] fcomp;
        reg [63:0] maxv;
        reg [63:0] tmp_cycles   [0:5-1];
        integer     tmp_indices  [0:5-1];
        real cpu_ratio;
        real mem_ratio;
        real comp_ratio;
        begin
            // Snapshot arrays
            for (j = 0; j < 5; j = j + 1) begin
                tmp_cycles[j]  = func_total_cycles[j];
                tmp_indices[j] = j;
            end
            $display("\n[profiler] ==== Runtime Profiling Report ====");
            $display("[profiler] Total attributed CPU cycles: %0d", total_cycles);
            // Find top 5 by selection
            for (k = 0; k < 5; k = k + 1) begin
                maxv = 0; sel = -1;
                for (j = 0; j < 5; j = j + 1) begin
                    if (tmp_cycles[j] > maxv) begin
                        maxv = tmp_cycles[j];
                        sel  = j;
                    end
                end
                if (sel >= 0 && maxv > 0) begin
                    fidx  = tmp_indices[sel];
                    ftotal = func_total_cycles[fidx];
                    fmem   = func_mem_cycles[fidx];
                    fcomp  = ftotal - fmem;
                    cpu_ratio  = (total_cycles > 0)? (100.0 * ftotal / total_cycles) : 0.0;
                    mem_ratio  = (ftotal > 0)? (100.0 * fmem / ftotal) : 0.0;
                    comp_ratio = (ftotal > 0)? (100.0 * fcomp / ftotal) : 0.0;
                    $display("[profiler] #%0d %0s [0x%0h..0x%0h]", k+1,
                             (func_name[fidx] != "") ? func_name[fidx] : "(unnamed)",
                             func_start[fidx], func_end[fidx]);
                    $display("           cycles=%0d (CPU %0.2f%%), mem=%0d (%0.2f%%), comp=%0d (%0.2f%%)",
                             ftotal, cpu_ratio, fmem, mem_ratio, fcomp, comp_ratio);
                    // Mark as used
                    tmp_cycles[sel] = 0;
                end
            end
            $display("[profiler] ====================================\n");
        end
    endtask
endmodule
