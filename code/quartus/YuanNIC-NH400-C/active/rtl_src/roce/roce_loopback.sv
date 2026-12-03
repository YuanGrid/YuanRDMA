// roce_loopback.sv
// 本机环回（MAC 时钟域）：RoCE 发往**本机**（DMAC == 本机 MAC 且 DIP == 本机 IP）的帧不出 MAC，
// 直接转回本卡的 RoCE 接收路径。用途：NCCL 的 GDR flush（连回自己的 QP 上发 1 字节 RDMA READ）、
// 同一张卡上两个 QP 互连、ib_write_bw 之类本机自测。
//
// 位置（roce_top）：
//   发送：u_lane_tx_mux（4 lane 汇成一路，RoCE 专用，还没和 QDMA 合流）→ 【分流】→ u_tx_mux 口 1
//   接收：u_rx_front（线路帧，ICRC 已校验）→ 【合流】→ u_rx_demux
//   两侧都在 mac_clk，没有新的跨时钟。
//
// 判据与 roce_rx_front 的 is_roce_frame 逐项相同（DMAC / EtherType 0x0800 / IPv4 IHL=5 / UDP / DIP /
//   dport 4791，外加 REG_CTRL.ENABLE 与 ~REG_CTRL.LB_DIS）：环回的帧恰好就是「从线路回来会被 rx_front
//   收下」的那些。发送侧的帧都由 roce_tx 组出、带 ICRC，不再校验；接收侧绕过 rx_front，所以环回帧不进
//   RX_ICRC_ERR / RX_DROP / 每 lane 帧数与 PFC 水位统计，TX_PKTS（roce_tx 出口计）与 RX_PKTS（rx_disp 计）照常计。
//
// 时序（mac_clk 390.63 MHz，tx_clkout ch23 余量只有 +0.017 ns）：判断与合流全部打拍，新逻辑不接进已有的组合路径。
//   分流：in（u_lane_tx_mux 的输出寄存片）→ sk1【寄存：数据 + 7 段比较结果 + sop】→ sk2【寄存：数据 + lb 位】
//         → lb=0：sk3（寄存片）→ u_tx_mux；lb=1：环回 FIFO。
//         比较拆两级：sk1 输入端每段只做 ≤ 24 位输入的等值比较（2 级 LUT），sk2 输入端做 7 段与 + sop 选择。
//         sk2 的 m_ready 只是 lb 位选 sk3.s_ready（寄存器）或 FIFO.s_ready（寄存器）。
//         线路方向的 RoCE 帧固定多 3 拍（≈ 7.7 ns），吞吐不变（skid 每拍一拍）。
//   合流：线路帧先进 ska，环回帧出 FIFO 后进 skb（输入端把末拍字节数展开成 keep），仲裁只看两个 skid 的
//         寄存器输出；选路 sel_q 是寄存器，在帧边界前一拍就定好下一帧走哪路，背靠背帧之间没有空拍。
//         输出直接接 rx_demux（它的输入本身有一级 skid，in_ready 只依赖寄存器）。线路方向多 1 拍。
//
// 仲裁与反压：
//   * 环回 FIFO 是**整帧 FIFO + 满则整帧丢弃**（axis_async_fifo FRAME_FIFO + DROP_WHEN_FULL，s_axis_tready 恒 1）。
//     这是故意的：同一 lane 的 roce_tx 既发请求也发 ACK / READ RESP，若环回能反压发送，就形成
//     TX → 环回 → RX demux → parse → 引擎 → TX 的依赖环（引擎等 TX 发响应、TX 等 RX 收下环回帧）。
//     丢帧与线路丢包同语义，靠 RC 的 go-back-N 恢复，计 LB_DROP。正常负载下 512 拍（32 个 MTU 1024 帧）不会满。
//   * 合流按帧轮询：两路都有帧时一帧一换，只有一路时不让。线路帧不会被饿死；环回占 RX 带宽时
//     rx_front 的暂存照常吸收、照常按水位发 PFC（与线路拥塞同一套机制）。
//
// 计数（mac 域事件，roce_gray_cnt 跨到 core 域，roce_debug 0x07D4 / 0x07D8 / 0x07DC 读）：
//   counter_lb_frames  分流进环回的帧数；counter_lb_drop 环回 FIFO 满整帧丢弃数；counter_lb_rx 合流进 RX 的环回帧数。
`default_nettype none
`timescale 1ns/1ps
module roce_loopback #(
    parameter int DATA_W  = 1024,
    parameter int USERF_W = 7,          // 末拍有效字节数（0 = 128），同 roce_tx_mux
    parameter int FIFO_DEPTH = 512      // 环回整帧 FIFO 深度（拍）；MTU 4096 帧 33 拍
)(
    input  wire                 mac_clk,
    input  wire                 mac_rst,
    input  wire                 core_clk,
    // 配置（core 域、准静态，内部两级同步到 mac 域，与 roce_rx_front 的 config_sync 相同做法）
    input  wire                 config_enable,      // REG_CTRL.ENABLE
    input  wire                 config_lb_enable,   // ~REG_CTRL.LB_DIS（复位 1 = 环回开）
    input  wire  [31:0]         config_ip,
    input  wire  [47:0]         config_mac,
    // 发送：来自 u_lane_tx_mux
    input  wire                 tx_in_valid,
    output wire                 tx_in_ready,
    input  wire  [DATA_W-1:0]   tx_in_data,
    input  wire  [USERF_W-1:0]  tx_in_last_bytes,
    input  wire                 tx_in_last,
    // 发送：去 u_tx_mux 口 1（线路）
    output wire                 tx_out_valid,
    input  wire                 tx_out_ready,
    output wire  [DATA_W-1:0]   tx_out_data,
    output wire  [USERF_W-1:0]  tx_out_last_bytes,
    output wire                 tx_out_last,
    // 接收：来自 u_rx_front（线路）
    input  wire                 rx_in_valid,
    output wire                 rx_in_ready,
    input  wire  [DATA_W-1:0]   rx_in_data,
    input  wire  [DATA_W/8-1:0] rx_in_keep,
    input  wire                 rx_in_last,
    // 接收：去 u_rx_demux
    output wire                 rx_out_valid,
    input  wire                 rx_out_ready,
    output wire  [DATA_W-1:0]   rx_out_data,
    output wire  [DATA_W/8-1:0] rx_out_keep,
    output wire                 rx_out_last,
    // 计数（core 域）
    output wire  [31:0]         counter_lb_frames,
    output wire  [31:0]         counter_lb_drop,
    output wire  [31:0]         counter_lb_rx
);
    localparam int KEEP_W = DATA_W / 8;
    localparam int TXW    = DATA_W + USERF_W + 1;          // {last, last_bytes, data}

    // ------------------------------------------------------------ 配置同步
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg [80:0] cfg_sync1;
    reg [80:0] cfg_sync2;
    always @(posedge mac_clk) begin
        cfg_sync1 <= {config_enable & config_lb_enable, config_ip, config_mac};
        cfg_sync2 <= cfg_sync1;
    end
    wire        lb_on     = cfg_sync2[80];
    wire [31:0] local_ip  = cfg_sync2[79:48];
    wire [47:0] local_mac = cfg_sync2[47:0];

    // ------------------------------------------------------------ 分流第 1 级：7 段比较 + sop
    // 输入来自 u_lane_tx_mux 的输出寄存片，比较只做 ≤ 16 位等值（每段 2 级 LUT），结果随数据寄存进 sk1。
    reg  in_frame;                                        // 输入侧：正处于帧中（已过首拍）
    wire in_fire = tx_in_valid && tx_in_ready;
    always @(posedge mac_clk) begin
        if (mac_rst)      in_frame <= 1'b0;
        else if (in_fire) in_frame <= !tx_in_last;
    end
    // 每段 ≤ 24 位输入（16 位对寄存器 = 32 输入，或 24 位对常量），都是 2 级 6 输入 LUT。
    wire [6:0] cmp_part;
    assign cmp_part[0] = (tx_in_data[0 +: 16]      == local_mac[15:0]);
    assign cmp_part[1] = (tx_in_data[16 +: 16]     == local_mac[31:16]);
    assign cmp_part[2] = (tx_in_data[32 +: 16]     == local_mac[47:32]);
    assign cmp_part[3] = (tx_in_data[30*8 +: 16]   == local_ip[15:0]);
    assign cmp_part[4] = (tx_in_data[32*8 +: 16]   == local_ip[31:16]);
    // 其余固定字段（常量比较）：EtherType 0x0800 + IPv4 IHL=5；UDP + dport 4791
    assign cmp_part[5] = (tx_in_data[12*8 +: 16]   == 16'h0008) && (tx_in_data[14*8 +: 8] == 8'h45);
    assign cmp_part[6] = (tx_in_data[23*8 +: 8]    == 8'h11)    && (tx_in_data[36*8 +: 16] == 16'hB712);

    wire             s1_valid, s1_ready;
    wire [TXW-1:0]   s1_beat;
    wire [6:0]       s1_part;
    wire             s1_sop;
    roce_skid #(.WIDTH(TXW + 8)) u_sk1 (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(tx_in_valid), .s_ready(tx_in_ready),
        .s_data({!in_frame, cmp_part, tx_in_last, tx_in_last_bytes, tx_in_data}),
        .m_valid(s1_valid), .m_ready(s1_ready),
        .m_data({s1_sop, s1_part, s1_beat})
    );

    // ------------------------------------------------------------ 分流第 2 级：整帧判定
    // 首拍：lb = 开关 && 7 段全中；后续拍沿用首拍的判定（lb_hold）。
    reg  lb_hold;
    wire s1_fire = s1_valid && s1_ready;
    wire s1_lb   = s1_sop ? (lb_on && (&s1_part)) : lb_hold;
    always @(posedge mac_clk) begin
        if (mac_rst)                lb_hold <= 1'b0;
        else if (s1_fire && s1_sop) lb_hold <= lb_on && (&s1_part);
    end

    wire             s2_valid, s2_ready, s2_lb;
    wire [TXW-1:0]   s2_beat;
    roce_skid #(.WIDTH(TXW + 1)) u_sk2 (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(s1_valid), .s_ready(s1_ready),
        .s_data({s1_lb, s1_beat}),
        .m_valid(s2_valid), .m_ready(s2_ready),
        .m_data({s2_lb, s2_beat})
    );

    // ------------------------------------------------------------ 分流出口
    wire sk3_s_ready, lbq_s_ready;
    assign s2_ready = s2_lb ? lbq_s_ready : sk3_s_ready;

    wire [TXW-1:0] s3_beat;
    roce_skid #(.WIDTH(TXW)) u_sk3 (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(s2_valid && !s2_lb), .s_ready(sk3_s_ready),
        .s_data(s2_beat),
        .m_valid(tx_out_valid), .m_ready(tx_out_ready),
        .m_data(s3_beat)
    );
    assign {tx_out_last, tx_out_last_bytes, tx_out_data} = s3_beat;

    // 环回整帧 FIFO（同一时钟；与 roce_tx_out 的 u_staging_fifo 同样把 axis_async_fifo 当同步 FIFO 用）。
    wire              lbq_m_valid, lbq_m_ready, lbq_m_last, lbq_overflow;
    wire [DATA_W-1:0] lbq_m_data;
    wire [USERF_W-1:0] lbq_m_last_bytes;
    axis_async_fifo #(
        .DEPTH(FIFO_DEPTH), .DATA_WIDTH(DATA_W), .KEEP_ENABLE(0), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(USERF_W),
        .FRAME_FIFO(1), .DROP_OVERSIZE_FRAME(1), .DROP_BAD_FRAME(0), .DROP_WHEN_FULL(1)
    ) u_lb_fifo (
        .s_clk(mac_clk), .s_rst(mac_rst),
        .s_axis_tdata(s2_beat[DATA_W-1:0]), .s_axis_tkeep('0),
        .s_axis_tvalid(s2_valid && s2_lb), .s_axis_tready(lbq_s_ready),
        .s_axis_tlast(s2_beat[TXW-1]), .s_axis_tid(8'd0), .s_axis_tdest(8'd0),
        .s_axis_tuser(s2_beat[DATA_W +: USERF_W]),
        .m_clk(mac_clk), .m_rst(mac_rst),
        .m_axis_tdata(lbq_m_data), .m_axis_tkeep(), .m_axis_tvalid(lbq_m_valid), .m_axis_tready(lbq_m_ready),
        .m_axis_tlast(lbq_m_last), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(lbq_m_last_bytes),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(lbq_overflow),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );

    // ------------------------------------------------------------ 合流输入级
    function automatic [KEEP_W-1:0] keep_from_length(input [USERF_W-1:0] n);
        keep_from_length = (n == '0) ? {KEEP_W{1'b1}} : ((KEEP_W'(1) << n) - KEEP_W'(1));
    endfunction
    localparam int RXW = DATA_W + KEEP_W + 1;              // {last, keep, data}

    wire           a_valid, a_ready, b_valid, b_ready;
    wire [RXW-1:0] a_beat, b_beat;
    roce_skid #(.WIDTH(RXW)) u_ska (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(rx_in_valid), .s_ready(rx_in_ready),
        .s_data({rx_in_last, rx_in_keep, rx_in_data}),
        .m_valid(a_valid), .m_ready(a_ready),
        .m_data(a_beat)
    );
    roce_skid #(.WIDTH(RXW)) u_skb (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(lbq_m_valid), .s_ready(lbq_m_ready),
        .s_data({lbq_m_last, (lbq_m_last ? keep_from_length(lbq_m_last_bytes) : {KEEP_W{1'b1}}), lbq_m_data}),
        .m_valid(b_valid), .m_ready(b_ready),
        .m_data(b_beat)
    );

    // ------------------------------------------------------------ 合流仲裁（按帧轮询）
    // sel_q：当前 / 下一帧走哪路（0 = 线路，1 = 环回）。在帧中保持；帧末拍握手那拍按「另一路有帧就换」
    // 定下一帧；空闲时（不在帧中、选中那路没有帧）若另一路有帧就换过去（多 1 拍，只在空闲时发生）。
    reg  sel_q, busy_q;
    wire cur_valid = sel_q ? b_valid : a_valid;
    wire cur_last  = sel_q ? b_beat[RXW-1] : a_beat[RXW-1];
    wire oth_valid = sel_q ? a_valid : b_valid;
    wire out_fire  = cur_valid && rx_out_ready;
    assign a_ready = !sel_q && rx_out_ready;
    assign b_ready =  sel_q && rx_out_ready;
    always @(posedge mac_clk) begin
        if (mac_rst) begin
            sel_q  <= 1'b0;
            busy_q <= 1'b0;
        end else if (out_fire) begin
            busy_q <= !cur_last;
            if (cur_last && oth_valid) sel_q <= !sel_q;
        end else if (!busy_q && !cur_valid && oth_valid) begin
            sel_q <= !sel_q;
        end
    end
    assign rx_out_valid = cur_valid;
    assign {rx_out_last, rx_out_keep, rx_out_data} = sel_q ? b_beat : a_beat;

    // synthesis translate_off
    // 帧内不许换路（busy_q 期间 sel_q 不变由上面的写法保证，这里逐拍核对）
    reg sel_d, busy_d;
    always @(posedge mac_clk) begin
        sel_d  <= sel_q;
        busy_d <= busy_q;
        if (!mac_rst && busy_d && busy_q && (sel_d != sel_q))
            $fatal(1, "roce_loopback: 帧中途换路（sel %0d -> %0d）", sel_d, sel_q);
    end
    // synthesis translate_on

    // ------------------------------------------------------------ 计数
    // mac 域计数器复位：本地寄存一份 mac_rst（同 roce_rx_front 的 mac_rst_stat 做法，避免长复位网直连计数器）。
    reg mac_rst_stat;
    always @(posedge mac_clk) mac_rst_stat <= mac_rst;
    reg ev_lb_frame, ev_lb_drop, ev_lb_rx;
    always @(posedge mac_clk) begin
        ev_lb_frame <= s2_valid && s2_lb && lbq_s_ready && s2_beat[TXW-1];
        ev_lb_drop  <= lbq_overflow;
        ev_lb_rx    <= b_valid && b_ready && b_beat[RXW-1];
    end
    roce_gray_cnt u_cnt_lb_frames (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_frame),
                                   .dest_clk(core_clk), .dest_count(counter_lb_frames));
    roce_gray_cnt u_cnt_lb_drop   (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_drop),
                                   .dest_clk(core_clk), .dest_count(counter_lb_drop));
    roce_gray_cnt u_cnt_lb_rx     (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_rx),
                                   .dest_clk(core_clk), .dest_count(counter_lb_rx));
endmodule
`default_nettype wire
