// roce_wr_pack.sv
// DMA 写数据拼拍：客户端每拍 IN_W/8 字节 → 写通路每拍 OUT_W/8 字节。
//   - 把 N = OUT_W/IN_W 个连续输入拍按字节序拼成一个输出拍（第 k 个输入拍放在 bit[k*IN_W +: IN_W]）；
//   - s_last 那一拍无论凑没凑满都立刻送出，没凑到的高位槽补 0。
// 于是输出拍序列就是「同一字节流按 OUT_W/8 字节切拍」的结果：每个写请求恰好
// ceil(len / (OUT_W/8)) 拍，第 0 字节在首拍 bit[7:0]，与 roce_dma_arb / roce_dma 的 WR_DW 约定一致。
// 末拍超出 len 的字节由 roce_dma 按请求长度算的 wstrb 屏蔽，这里不管。
//
// s_last 必须标出**每个写请求**的末拍（请求之间不能跨拍拼）。引擎里的用法：
//   - dma_test（客户端 3）：写数据就是 roce_dma_rd_narrow 之后的 128 B 窄读拍，last 取同拍的读 last；
//   - resp / req（客户端 0/1）在 RX_DW < WR_DW 时：写数据就是 RX payload 拍，last 取 rx_payload_last。
//
// IN_W == OUT_W 时纯连线，与不经过本模块逐位等价（s_last、clk、rst 不用）。
// N > 1 时 s_ready 在「本拍不送出」时恒 1（拍被收进暂存），送出时等于 m_ready；
// 暂存只有 N-1 个槽，不需要复位，只有槽下标 idx 复位。
//
// IN_SKID（默认 0 = 上面的行为逐字不变）：输入先进一个 roce_skid（RING，{s_last, s_data} 一起存），
// 拼拍逻辑只看 skid 出口。端口语义不变（同一字节流、同样按 s_last 切请求），只是输入到输出多 1 拍固定延迟，
// s_ready 变成 skid 的寄存器（不再组合跟着 m_ready）。给客户端 3（dma_test）用：它的写数据就是共用读数据
// u_read_data_skid 的出口（dma_test 里 write = read 直连），core_clk 上原有 u_read_data_skid|main_data →
// u_arb 写数据选择 Select_2329（长线）和 → u_arb write_owner_oh（经 s_last → emit
// → m_valid）。加这一级后长线落在寄存器到寄存器段，拼拍与仲裁只看本地寄存器。
`default_nettype none
`timescale 1ns/1ps
module roce_wr_pack #(
    parameter int IN_W  = 1024,
    parameter int OUT_W = 2048,
    parameter bit IN_SKID = 1'b0
)(
    input  wire              clk,
    input  wire              rst,
    input  wire              s_valid,
    output wire              s_ready,
    input  wire [IN_W-1:0]   s_data,
    input  wire              s_last,
    output wire              m_valid,
    input  wire              m_ready,
    output wire [OUT_W-1:0]  m_data
);
    localparam int N = OUT_W / IN_W;

    initial begin
        if (IN_W <= 0 || OUT_W < IN_W || (OUT_W % IN_W) != 0 || (N & (N - 1)) != 0)
            $fatal(1, "roce_wr_pack: OUT_W=%0d 必须是 IN_W=%0d 的 2 的幂倍", OUT_W, IN_W);
    end

    // 拼拍逻辑的输入：IN_SKID=0 时就是端口，=1 时是输入 skid 的出口
    wire              p_valid, p_ready, p_last;
    wire [IN_W-1:0]   p_data;
    generate
        if (IN_SKID) begin : g_in_skid
            roce_skid #(.WIDTH(IN_W + 1), .RING(1'b1)) u_in_skid (
                .clk(clk), .rst(rst),
                .s_valid(s_valid), .s_ready(s_ready),
                .s_data({s_last, s_data}),
                .m_valid(p_valid), .m_ready(p_ready),
                .m_data({p_last, p_data})
            );
        end else begin : g_in_direct
            assign p_valid = s_valid;
            assign s_ready = p_ready;
            assign p_data  = s_data;
            assign p_last  = s_last;
        end
    endgenerate

    genvar k;
    generate
        if (IN_W <= 0 || OUT_W < IN_W || (OUT_W % IN_W) != 0 || (N & (N - 1)) != 0) begin : g_bad
            // 非法参数：上面的 initial $fatal 只在仿真零时刻 / Quartus 分析期生效，lint 不执行 initial。
            // 例化一个不存在、名字即说明的模块，让 lint 与综合都在展开期直接报错。
            roce_wr_pack_OUT_W_must_be_power_of_2_multiple_of_IN_W u_param_error ();
        end else if (N == 1) begin : g_pass
            assign m_valid = p_valid;
            assign p_ready = m_ready;
            assign m_data  = p_data;
        end else begin : g_pack
            localparam int IW = $clog2(N);
            reg  [IW-1:0]            idx;              // 本拍落在输出拍的第几个槽
            reg  [IN_W-1:0]          acc [N-1];        // 已收的低位槽（槽 N-1 不暂存：到它必送出）
            wire                     emit = p_last || (idx == IW'(N - 1));

            assign m_valid = p_valid && emit;
            assign p_ready = emit ? m_ready : 1'b1;

            // 槽 k：k < idx 取暂存，k == idx 取本拍输入，k > idx 补 0
            for (k = 0; k < N; k = k + 1) begin : g_slot
                if (k < N - 1) begin : g_lo
                    assign m_data[k*IN_W +: IN_W] = (IW'(k) <  idx) ? acc[k] :
                                                    (IW'(k) == idx) ? p_data : {IN_W{1'b0}};
                    always @(posedge clk)
                        if (p_valid && !emit && idx == IW'(k)) acc[k] <= p_data;
                end else begin : g_hi
                    assign m_data[k*IN_W +: IN_W] = (IW'(k) == idx) ? p_data : {IN_W{1'b0}};
                end
            end

            always @(posedge clk) begin
                if (rst)                    idx <= '0;
                else if (p_valid && p_ready) idx <= emit ? '0 : idx + IW'(1);
            end
        end
    endgenerate
endmodule
`default_nettype wire
