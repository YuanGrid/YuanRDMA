// roce_gray_cnt.sv
// 快时钟域事件计数（每拍最多 +1），格雷码跨到慢时钟域读出。用于 MAC 域的统计计数器。
// B0138：source_increment / source_rst 先在 source_clk 域打 IN_PIPE 拍再进计数器。
//   B0137 mac_clk（tx_clkout|ch23）setup −0.521 / 3000 条违例全部落在本模块的 binary_count / gray_count：事件源（FIFO 指针比较、
//   握手与）与计数器之间是长布线 + 32 位进位链；B0136 同一批路径只剩 +0.003。打拍后事件源 → 寄存器只剩组合与布线，
//   寄存器 → 计数器只有进位链，fitter 可以把中间寄存器放在两者之间。复位同样打拍（dont_merge，防综合把各实例的复位副本并回
//   一个高扇出寄存器）。代价只是计数晚 IN_PIPE 拍：输出本来就是跨域观测量，读侧一律用增量；复位期间的事件照旧不计
//   （与复位同拍的事件在第一拍就被清掉，复位拍数 ≥ 1 时与改前逐拍等价，见 test/sim/gray_cnt_pipe）。
`default_nettype none
`timescale 1ns/1ps
module roce_gray_cnt #(
    parameter int W = 32,
    parameter int IN_PIPE = 2       // 0 = 改前行为（台子做对照用）
)(
    input  wire          source_clk,
    input  wire          source_rst,
    input  wire          source_increment,
    input  wire          dest_clk,
    output reg  [W-1:0]  dest_count
);
    wire cnt_inc, cnt_rst;
    generate
        if (IN_PIPE == 0) begin : g_nopipe
            assign cnt_inc = source_increment;
            assign cnt_rst = source_rst;
        end else begin : g_pipe
            (* dont_merge *) reg [IN_PIPE-1:0] inc_pipe;
            (* dont_merge *) reg [IN_PIPE-1:0] rst_pipe;
            always @(posedge source_clk) begin
                inc_pipe[0] <= source_increment && !source_rst;
                rst_pipe[0] <= source_rst;
                for (int k = 1; k < IN_PIPE; k++) begin
                    inc_pipe[k] <= inc_pipe[k-1];
                    rst_pipe[k] <= rst_pipe[k-1];
                end
            end
            assign cnt_inc = inc_pipe[IN_PIPE-1];
            assign cnt_rst = rst_pipe[IN_PIPE-1];
        end
    endgenerate

    reg [W-1:0] binary_count, gray_count;
    always @(posedge source_clk) begin
        if (cnt_rst) begin
            binary_count  <= '0;
            gray_count <= '0;
        end else begin
            if (cnt_inc) binary_count <= binary_count + 1'b1;
            gray_count <= binary_count ^ (binary_count >> 1);
        end
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg [W-1:0] gray_sync1, gray_sync2;
    always @(posedge dest_clk) begin
        gray_sync1 <= gray_count;
        gray_sync2 <= gray_sync1;
    end

    integer bit_index;
    always @(posedge dest_clk) begin
        dest_count[W-1] <= gray_sync2[W-1];
        for (bit_index = W-2; bit_index >= 0; bit_index = bit_index - 1)
            dest_count[bit_index] <= gray_to_binary_bit(bit_index);
    end
    function automatic logic gray_to_binary_bit(input integer position);
        logic parity;
        parity = 1'b0;
        for (int higher = W-1; higher >= position; higher--) parity ^= gray_sync2[higher];
        return parity;
    endfunction
endmodule
`default_nettype wire
