// roce_tx_mux.sv
// MAC 时钟域 2:1 包仲裁：原 QDMA 发包流（口 0）与 RDMA 引擎发包流（口 1），
// 按包轮询，包内不切换。两路输入都必须包内无气泡（QDMA 侧经 u91 寄存器片、
// RDMA 侧经 frame FIFO 保证）。输出经 axi_stream_register_slice 打一拍。
// 数据格式沿用 qdma_to_select_*：1024 bit，usef = 最后一拍有效字节数（0 表示 128）。
`default_nettype none
`timescale 1ns/1ps
module roce_tx_mux #(
    parameter int DATA_W  = 1024,
    parameter int USERF_W = 7,
    // 包内空洞超时（clk 拍）。B6395 上板实测：对端掉链时 QDMA 那一路的半包被截断，
    // tlast 永远不来，in_packet 卡在 1，另一路被永久挡住 —— 整条 TX 停摆（ping 都不通）。
    // 超时后主动放弃这个残包：in_packet 清零、切换优先口、abort 计数 +1。
    // 残包已经发到线上，对端会按 FCS/ICRC 扔掉，代价只是丢一个包，换回通路可用。
    parameter int IDLE_TIMEOUT = 4096,
    // 输入侧两级 skid（roce_skid，s_ready 全寄存器）。B0138 mac_clk 最差（+0.000，13 端点）与 B0135（+0.020）都是
    // 「上游 roce_tx_mux 出口 slice 的 filled → 本级 chosen_port → in_ready → 回到上游 slice 的状态」这个只有一个寄存器的环：
    // 本级 ready 依赖上游 valid（chosen_port 由 in_valid 定），上游 valid 又依赖本级 ready，重定时挪不出余量，
    // 而两级 mux 各贴各的 lane（B0138：X230 ↔ X216，再加上被推到 X258 / X222 的超级寄存器）。
    // 开 IN_SKID 后上游看到的 ready 来自 skid 的寄存器（环在 skid 与上游 slice 之间变成两个寄存器的往返），
    // 「valid → chosen_port → ready → 状态」只在 skid 与本级之间（贴在一起）。代价：本级多 1 拍延迟、2 × 2 ×（DATA_W + USERF_W + 1）个寄存器；
    // roce_skid 满速 1 拍/拍，上游包内连续则 skid 输出包内连续（不引入包内气泡）。0 = 原结构逐字不变。
    parameter bit IN_SKID = 1'b0,
    // B0143：IN_SKID 的两个输入 skid 用 roce_skid 的 RING 实现（端口逐拍等价，只在 IN_SKID=1 时有意义）。B0142 mac_clk：
    // u_lane_tx_mux|in_packet / selected_port / priority_port / u_in_skid main_valid → u_in_skid|main_data（-0.041～+0.013，约 290 条，lv2）
    // 是「本级 chosen_port → ir → 1032 位 main_data 装载使能」的扇出加长线。RING 下 ir 只进读指针 / 占用位；
    // 代价是 id 多一级 2 选 1（读指针是寄存器），它与 chosen_port 的计算并行，到 u_out_slice 的数据路径仍是两级。0 = 原结构。
    parameter bit IN_SKID_RING = 1'b0
)(
    input  wire                clk,
    input  wire                rst_n,
    input  wire  [1:0]         in_valid,
    input  wire  [2*DATA_W-1:0] in_data,
    input  wire  [2*USERF_W-1:0] in_last_bytes,
    input  wire  [1:0]         in_last,
    output wire  [1:0]         in_ready,
    output wire                out_valid,
    output wire  [DATA_W-1:0]  out_data,
    output wire  [USERF_W-1:0] out_last_bytes,
    output wire                out_last,
    input  wire                out_ready,
    // 调试：{in_packet, selected_port, priority_port}，见 roce_debug.sv 的 TX_MERGE_STATE
    output wire  [2:0]         debug_state,
    // 因包内空洞超时被放弃的残包个数（饱和 0xFFFF），正常应恒为 0
    output wire  [15:0]        aborted_packets
);
    reg        in_packet;      // 正在转发一个包
    reg        selected_port;       // 当前/上次选中的口
    reg        priority_port;      // 下一次优先的口
    reg [15:0] abort_count;
    reg [15:0] idle_count;

    // 本级仲裁看到的输入（IN_SKID=0 时就是端口本身）
    wire [1:0]           iv;
    wire [2*DATA_W-1:0]  id;
    wire [2*USERF_W-1:0] ilb;
    wire [1:0]           il;
    wire [1:0]           ir;
    genvar p;
    generate
        if (IN_SKID) begin : gen_in_skid
            for (p = 0; p < 2; p = p + 1) begin : gen_port
                roce_skid #(.WIDTH(DATA_W + USERF_W + 1), .RING(IN_SKID_RING)) u_in_skid (
                    .clk(clk), .rst(!rst_n),
                    .s_valid(in_valid[p]), .s_ready(in_ready[p]),
                    .s_data({in_last[p], in_last_bytes[p*USERF_W +: USERF_W], in_data[p*DATA_W +: DATA_W]}),
                    .m_valid(iv[p]), .m_ready(ir[p]),
                    .m_data({il[p], ilb[p*USERF_W +: USERF_W], id[p*DATA_W +: DATA_W]})
                );
            end
        end else begin : gen_no_skid
            assign iv = in_valid;
            assign id = in_data;
            assign ilb = in_last_bytes;
            assign il = in_last;
            assign in_ready = ir;
        end
    endgenerate

    wire       chosen_port = in_packet ? selected_port : (iv[priority_port] ? priority_port : ~priority_port);
    wire       chosen_valid    = iv[chosen_port];
    wire       slice_ready;

    assign ir = {chosen_port & slice_ready, ~chosen_port & slice_ready};

    // 包内空洞判定：在包里、本拍没有数据可发
    wire       in_gap   = in_packet && !chosen_valid;
    wire       gap_hit  = in_gap && (idle_count >= 16'(IDLE_TIMEOUT - 1));

    always @(posedge clk) begin
        if (!rst_n) begin
            in_packet     <= 1'b0;
            selected_port <= 1'b0;
            priority_port <= 1'b0;
            abort_count   <= 16'd0;
            idle_count    <= 16'd0;
        end else if (gap_hit) begin
            // 放弃残包，切到另一路
            in_packet     <= 1'b0;
            priority_port <= ~selected_port;
            idle_count    <= 16'd0;
            if (abort_count != 16'hFFFF)
                abort_count <= abort_count + 16'd1;
        end else if (chosen_valid && slice_ready) begin
            selected_port  <= chosen_port;
            in_packet <= !il[chosen_port];
            idle_count <= 16'd0;
            if (il[chosen_port])
                priority_port <= ~chosen_port;
        end else begin
            idle_count <= in_gap ? (idle_count + 16'd1) : 16'd0;
        end
    end

    axi_stream_register_slice #(
        .TDATA_W (DATA_W ),
        .TID_W   (1      ),
        .TDEST_W (1      ),
        .TUSER_W (USERF_W),
        .MODE    ("full" )
    ) u_out_slice (
        .s_axis_tvalid (chosen_valid                                  ),
        .s_axis_tdata  (id[chosen_port*DATA_W +: DATA_W]           ),
        .s_axis_tkeep  ('0                                 ),
        .s_axis_tlast  (il[chosen_port]                            ),
        .s_axis_tid    (1'b0                               ),
        .s_axis_tdest  (1'b0                               ),
        .s_axis_tuser  (ilb[chosen_port*USERF_W +: USERF_W]        ),
        .s_axis_tready (slice_ready                                  ),
        .m_axis_tvalid (out_valid                            ),
        .m_axis_tdata  (out_data                             ),
        .m_axis_tkeep  (                                   ),
        .m_axis_tlast  (out_last                             ),
        .m_axis_tid    (                                   ),
        .m_axis_tdest  (                                   ),
        .m_axis_tuser  (out_last_bytes                             ),
        .m_axis_tready (out_ready                            ),
        .aclk          (clk                                ),
        .aresetn       (rst_n                              )
    );
    assign debug_state = {in_packet, selected_port, priority_port};
    assign aborted_packets = abort_count;
endmodule
`default_nettype wire
