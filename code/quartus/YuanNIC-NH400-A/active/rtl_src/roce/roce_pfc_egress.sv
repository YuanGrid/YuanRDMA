// roce_pfc_egress.sv
// 每条 RoCE lane 的 TX 出口 PFC 门控（mac_clk 域），位于 roce_tx_out（帧 FIFO 输出）与 TX 汇合之间。
//
// 为什么要在出口挡（只在派发处挡不够）
//   802.3bs 规定 400G 收到 PFC/PAUSE 后必须在 905 pause_quanta（≈ 1.16 µs，线上 ≈ 58 KB）内停发。
//   roce_req 的派发门控只挡新 WQE；已经进流水的包——每 lane roce_tx 在途 16 个 job、roce_tx_out
//   的 staging/帧 FIFO——4 lane 合计可能有 200 KB 以上，全放出去会撑爆交换机 headroom、造成丢包。
//   这里在**帧边界**按帧头 TOS[7:5] 挡：pause 生效后本 lane 至多再发完正在发的那一帧。
//
// 语义
//   - 只在 SOP 判定，包内不打断（下游 roce_tx_mux 要求包内无气泡）。
//   - blocked = gate && (pause[8] || pause[TOS[7:5]])；帧头不是 IPv4（不会发生，引擎只发 RoCEv2）时按 prio 0 处理。
//   - 被挡时 s_ready=0（帧留在 FIFO 里），m_valid 不拉高；pause 释放后原样发出，不丢不改。
//   - 代价：同一 lane 里排在被挡帧后面的其他优先级帧也要等（HOL）。派发门控已把新包挡在源头，
//     被困住的只有 pause 前已在流水里的那部分；要彻底消除需要每 lane 按优先级分队列（v2）。
//
// 时序（415 MHz）：输出走 roce_skid，m_valid/m_data 是寄存器；s_ready 是 skid 的寄存器输出与
//   hold 的与。hold = SOP && valid && blocked，其中 blocked 只依赖 s_data 的 3 位与寄存后的 pause，
//   一级 8:1 选择 + 与门。
//
// B0143（mac_clk）：B0142 最差的一组之一是上游 u_tx_out|u_split_skid 的自环（-0.113～-0.119，545 条，lv3）：
//   split_skid 队头的优先级边带 → 本模块 8 选 1（Mux_0）→ hold → s_ready → split_skid 1051 位 main_data 的装载使能，
//   末跳 LUT → 远端 ENA 0.886 ns。改法分三处，端口行为逐拍不变（test/sim/tx_egress_chain：REF = 7df8cf0 的 roce_tx_out + 本模块）：
//   - pv_q：gate 与 pause 先合成每优先级一位再寄存（pv_q[p] = gate_q && (pause_q[8] || pause_q[p]) 的同拍值，直接从 gate_enable /
//     pause_p 算，不多延迟）。blocked = !cnp && pv_q[prio]，少了 gate / 802.3x 两个输入，8 选 1 之后一级就出 hold；
//   - CNP_IN = 1：CNP 旁路判据由上游 roce_tx_out 在拆拍之前按同一拍数据算好（s_cnp，与 s_data 同拍），
//     不再在这里做 32 位比较——上游 skid 开 RING 后 s_data 多一级 2 选 1，比较若还在这里，这条环要 5～6 级；
//   - SKID_RING = 1：本模块输出 skid 用 2 项环形缓冲（roce_skid RING），hold 只进它的写指针 / 占用位，
//     不再去驱动 1051 位的装载使能（原结构 main_data 的使能里有 s_valid = 上游 valid && !hold）。
//   三个参数默认 0 时 CNP 仍按 s_data 比较、skid 仍是原结构；pv_q 不带参数（与原 blocked 逐拍等价，见下）。
`default_nettype none
`timescale 1ns/1ps
module roce_pfc_egress #(
    parameter int DATA_W  = 1024,
    parameter int USERF_W = 7,
    parameter int PRIO_SB_LSB = -1,           // ≥ 0 时出口优先级取 s_last_bytes[PRIO_SB_LSB +: 3]，否则取 TOS[7:5]
    parameter bit CNP_IN      = 1'b0,         // B0143：1 = CNP 旁路判据取 s_cnp（上游按同一拍 s_data 算好），0 = 本模块比较 s_data
    parameter bit SKID_RING   = 1'b0          // B0143：输出 skid 用 roce_skid 的 RING 实现（端口逐拍等价）
)(
    input  wire                 clk,          // mac_clk
    input  wire                 rst,
    input  wire                 gate_enable,  // CTRL.EGRESS_GATE（已在 mac 域）
    input  wire  [8:0]          pause,        // 收方向生效 pause（mac 域）：[8]=802.3x
    input  wire                 s_valid,
    output wire                 s_ready,
    input  wire  [DATA_W-1:0]   s_data,
    input  wire                 s_cnp,        // CNP_IN = 1 时用：本拍 s_data 是不是 CNP 帧头（IPv4 + UDP + opcode 0x81）
    input  wire  [USERF_W-1:0]  s_last_bytes,
    input  wire                 s_last,
    output wire                 m_valid,
    input  wire                 m_ready,
    output wire  [DATA_W-1:0]   m_data,
    output wire  [USERF_W-1:0]  m_last_bytes,
    output wire                 m_last,
    output wire                 hold          // 观测：本拍有帧被挡在出口
);
    // pause 多打一拍（pause_p → pause_q）。B0138 mac_clk 第三组 +0.008 是 `u_pfc|pause_lvl → gen_lane[0].u_engine|u_pfc_egress|pause_q`，
    // 0 级逻辑、纯长线 2.16 ns（u_pfc 在 roce_top 中间、lane 0 在边上），一个寄存器到另一个寄存器之间重定时没有寄存器可挪。
    // 多一级后两段各走一半（pause_p 可被放到中途或推进超级寄存器）。代价：pause 生效晚 1 个 mac_clk 拍（2.4 ns），
    // 802.3bs 要求 905 quanta ≈ 1.16 µs 内停发，可以忽略。端口行为 = 改前模块的 pause 输入延迟 1 拍（test/sim/pfc_egress_delay 逐拍核对）。
    // 只这一级不够：源端 pause_lvl 同时广播给 4 个 lane，走线是共用的一棵树，pause_p 只能在分叉之后挪。所以 roce_pfc 又给
    // 每个 lane 单独寄存了一份（pause_mac_lane，roce_pfc 的 g_pause_lane），本模块的 pause 输入接的就是那一份。
    reg  [8:0] pause_p;
    // B0143：原来第二级是 pause_q / gate_q 两组寄存器，blocked = gate_q && !cnp && (pause_q[8] || pause_q[prio])。
    // 现在第二级直接寄存每优先级的「挡不挡」：pv_q[p] <= gate_enable && (pause_p[8] || pause_p[p])。
    // pv_q(t) 用的是 t-1 拍的 gate_enable / pause_p，正是原来 gate_q(t) / pause_q(t) 的值，所以 pv_q[p] 恒等于
    // gate_q && (pause_q[8] || pause_q[p])，blocked 逐拍不变；8 选 1 的数据输入从「pause_q 8 位 + pause_q[8] + gate_q」
    // 变成 pv_q 8 位，hold 少一级。
    reg  [7:0] pv_q;
    always @(posedge clk) begin
        pause_p <= pause;
        for (int p = 0; p < 8; p++)
            pv_q[p] <= gate_enable && (pause_p[8] || pause_p[p]);
    end

    reg  in_packet;                                     // 已放行当前帧的首拍
    // PRIO_SB_LSB ≥ 0 时优先级取 s_last_bytes 里 roce_tx 算好的 egress_prio（vlan_en ? PCP : TOS[7:5]，
    // 见 roce_pkg TX_SB_W），否则取帧头 IPv4 TOS[7:5]（以太网头 14 B 后第 2 字节）。两种都是寄存器位直接做 8 选 1 索引。
    wire [2:0] head_prio;
    generate
        if (PRIO_SB_LSB >= 0) begin : g_prio_sb
            assign head_prio = s_last_bytes[PRIO_SB_LSB +: 3];
        end else begin : g_prio_tos
            assign head_prio = s_data[15*8 + 5 +: 3];
        end
    endgenerate
    // CNP 旁路（B6435）：CNP 是拥塞的**解除**信号，被出口门控挡住就成死锁——
    // 对端在 CNP 自己的优先级（默认 DSCP 48 → prio6）上按住 PFC 或 802.3x 时，
    // 本端 CNP 永远出不去，对端收不到降速信号、PFC 也不会撤，正反馈锁死。
    // 判据：IPv4（EtherType 0x0800）+ UDP（proto 17）+ BTH opcode 0x81，三段都在首拍内。
    // CNP_IN = 1 时这三段比较由上游 roce_tx_out 在拆拍前做（同一个式子、同一拍数据），这里只取结果。
    wire is_ipv4   = (s_data[12*8 +: 16] == 16'h0008);
    wire is_udp    = (s_data[23*8 +: 8]  == 8'h11);
    wire is_cnp    = (s_data[42*8 +: 8]  == 8'h81);   // BTH opcode CNP（roce_pkg::OP_CNP）
    wire cnp_bypass = CNP_IN ? s_cnp : (is_ipv4 && is_udp && is_cnp);
    wire blocked  = !cnp_bypass && pv_q[head_prio];
    assign hold   = s_valid && !in_packet && blocked;

    wire skid_ready;
    assign s_ready = skid_ready && !hold;
    wire take = s_valid && s_ready;
    always @(posedge clk) begin
        if (rst)       in_packet <= 1'b0;
        else if (take) in_packet <= !s_last;
    end

    roce_skid #(.WIDTH(DATA_W + USERF_W + 1), .RING(SKID_RING)) u_skid (
        .clk(clk), .rst(rst),
        .s_valid(s_valid && !hold), .s_ready(skid_ready),
        .s_data({s_last, s_last_bytes, s_data}),
        .m_valid(m_valid), .m_ready(m_ready),
        .m_data({m_last, m_last_bytes, m_data})
    );
endmodule
`default_nettype wire
