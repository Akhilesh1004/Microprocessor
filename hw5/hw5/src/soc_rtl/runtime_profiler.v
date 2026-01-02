`timescale 1ns / 1ps
// =============================================================================
//  Program : runtime_profiler.v
//  Author  : Codex CLI
//  Date    : Sep/30/2025
// -----------------------------------------------------------------------------
//  Description:
//  Runtime profiler that collects per-function cycle statistics.
//  - Tracks total cycles and memory cycles per function using PC-to-range map.
//  - Reports top-five hotspots by total cycles with ratios.
//
//  Integration notes:
//  - Instantiate inside core_top and connect:
//      clk_i, rst_i, pc_valid_i, pc_i (nxt_unwb_PC), memory_cycle_i.
//  - Provide a symbol table file "profile_symbols.txt" with lines:
//        <start_hex> <end_hex> <name>
//    Example:
//        00010000 000101FF coremark_main
//        00010200 0001037F core_state_transition
//    The file is searched in CWD and src/soc_rtl/.
//  - From the testbench, call the task:
//        Aquila_SoC.RISCV_CORE0.RuntimeProfiler.dump_report();
//    before $finish to print the profiling summary.
// -----------------------------------------------------------------------------
module runtime_profiler #(
    parameter integer XLEN = 32,
    parameter integer MAX_FUNCS = 256,
    parameter integer NAME_LEN  = 48  // bytes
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
    integer func_count;
    reg [XLEN-1:0] func_start [0:MAX_FUNCS-1];
    reg [XLEN-1:0] func_end   [0:MAX_FUNCS-1];
    reg [8*NAME_LEN-1:0] func_name [0:MAX_FUNCS-1];
    // -------------------------------
    // Counters
    // -------------------------------
    reg [63:0] total_cycles;
    reg [63:0] func_total_cycles [0:MAX_FUNCS-1];
    reg [63:0] func_mem_cycles   [0:MAX_FUNCS-1];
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
    integer i;
    function integer pc_to_func_idx;
        input [XLEN-1:0] pc;
        integer idx;
        begin
            pc_to_func_idx = -1;
            for (idx = 0; idx < func_count; idx = idx + 1) begin
                if (pc >= func_start[idx] && pc <= func_end[idx]) begin
                    pc_to_func_idx = idx;
                end
            end
            if (pc_to_func_idx < 0) begin
                pc_to_func_idx = 0; // bucket to index 0 if unmatched
            end
        end
    endfunction
    // -------------------------------
    // Initialization: load symbols (inline 5-entry table per request)
    // -------------------------------
    initial begin : load_symbols
        integer idx;
        // defaults
        total_cycles = 0;
        for (idx = 0; idx < MAX_FUNCS; idx = idx + 1) begin
            func_total_cycles[idx] = 0;
            func_mem_cycles[idx]   = 0;
            func_start[idx]        = {XLEN{1'b0}};
            func_end[idx]          = {XLEN{1'b0}};
            func_name[idx]         = "";
        end

        // Fixed 5 function ranges (edit as needed)
        func_count = 5;
        // Function 0
        func_start[0] = 32'h0001_1000; func_end[0] = 32'h0001_100F; func_name[0] = "F0";
        // Function 1
        func_start[1] = 32'h0001_2000; func_end[1] = 32'h0001_20FF; func_name[1] = "F1";
        // Function 2
        func_start[2] = 32'h0001_3000; func_end[2] = 32'h0001_30FF; func_name[2] = "F2";
        // Function 3
        func_start[3] = 32'h0001_4000; func_end[3] = 32'h0001_40FF; func_name[3] = "F3";
        // Function 4
        func_start[4] = 32'h0001_5000; func_end[4] = 32'h0001_50FF; func_name[4] = "F4";

        $display("[profiler] Loaded %0d inline function ranges.", func_count);
    end
    // -------------------------------
    // Per-cycle accounting
    // -------------------------------
    always @(posedge clk_i) begin
        if (rst_i) begin
            total_cycles <= 0;
            for (i = 0; i < MAX_FUNCS; i = i + 1) begin
                func_total_cycles[i] <= 0;
                func_mem_cycles[i]   <= 0;
            end
        end else if (pc_valid_i) begin
            integer idx;
            idx = pc_to_func_idx(pc_i);
            total_cycles <= total_cycles + 1;
            func_total_cycles[idx] <= func_total_cycles[idx] + 1;
            if (memory_cycle_i)
                func_mem_cycles[idx] <= func_mem_cycles[idx] + 1;
        end
    end
    // -------------------------------
    // Reporting task: print top-five hotspots
    // -------------------------------
    task dump_report;
        integer k, j, sel;
        reg [63:0] maxv;
        reg [63:0] tmp_cycles   [0:MAX_FUNCS-1];
        integer     tmp_indices  [0:MAX_FUNCS-1];
        begin
            // Snapshot arrays
            for (j = 0; j < func_count; j = j + 1) begin
                tmp_cycles[j]  = func_total_cycles[j];
                tmp_indices[j] = j;
            end
            $display("\n[profiler] ==== Runtime Profiling Report ====");
            $display("[profiler] Total attributed CPU cycles: %0d", total_cycles);
            // Find top 5 by selection
            for (k = 0; k < 5; k = k + 1) begin
                maxv = 0; sel = -1;
                for (j = 0; j < func_count; j = j + 1) begin
                    if (tmp_cycles[j] > maxv) begin
                        maxv = tmp_cycles[j];
                        sel  = j;
                    end
                end
                if (sel >= 0 && maxv > 0) begin
                    integer fidx;
                    reg [63:0] ftotal;
                    reg [63:0] fmem;
                    reg [63:0] fcomp;
                    real cpu_ratio;
                    real mem_ratio;
                    real comp_ratio;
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
