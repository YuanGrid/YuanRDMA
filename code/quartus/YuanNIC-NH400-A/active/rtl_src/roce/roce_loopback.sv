// roce_loopback.sv
// 本机环回（MAC 时钟域）：RoCE 发往**本机**（DMAC == 本机 MAC 且 DIP + 发送边带 VLAN 命中本机 GID 表）的帧不出 MAC，
// 直接转回本卡的 RoCE 接收路径。用途：NCCL 的 GDR flush（连回自己的 QP 上发 1 字节 RDMA READ）、
// 同一张卡上两个 QP 互连、ib_write_bw 之类本机自测。
//
// 位置（roce_top）：
//   发送：u_lane_tx_mux（4 lane 汇成一路，RoCE 专用，还没和 QDMA 合流）→ 【分流】→ u_tx_mux 口 1
//   接收：u_rx_front（线路帧，ICRC 已校验）→ 【合流】→ u_rx_demux
//   两侧都在 mac_clk，没有新的跨时钟。
//
// 判据与 roce_rx_front 的 is_roce_frame 逐项相同（DMAC / EtherType 0x0800 / IPv4 IHL=5 / UDP / dport 4791，
//   外加 REG_CTRL.ENABLE 与 ~REG_CTRL.LB_DIS），DIP 与 roce_vlan_rx 用同一个 roce_pkg::gid_entry_hit：
//   GID 表 16 项 + REG_IPV4（下标 16），每项「IP 相等 && VID 条件」，VID_STRICT 的语义见 roce_pkg。环回帧还没插 tag
//   （roce_vlan_tx 在环回之后），「帧带 tag / VID」取发送边带 USERF[LB_W +: 16] = {vlan_en, PCP, VID}，也就是这帧上线后
//   roce_vlan_rx 会看到的 tag。所以环回的帧恰好就是「从线路回来会被 rx_front 收下」的那些；VID_STRICT = 1 时 sgid 与
//   目的 GID 的 VLAN 不同的本机互发判为「不是本机」，照常上线（待对端 CX7 核实）。
//   发送侧的帧都由 roce_tx 组出、带 ICRC，不再校验；接收侧绕过 rx_front，所以环回帧不进
//   RX_ICRC_ERR / RX_DROP / 每 lane 帧数与 PFC 水位统计，TX_PKTS（roce_tx 出口计）与 RX_PKTS（rx_disp 计）照常计。
//
// 时序（mac_clk 390.63 MHz，tx_clkout ch23 余量只有 +0.017 ns）：判断与合流全部打拍，新逻辑不接进已有的组合路径。
//   分流：in（u_lane_tx_mux 的输出寄存片）→ sk1【寄存：数据 + 每项 IP 两段 / VID 比较 + MAC / 常量 5 段 + sop】
//         → skh【寄存：数据 + 17 项命中 + MAC / 常量段全中】→ sk2【寄存：数据 + lb 位】
//         → lb=0：sk3（寄存片）→ u_tx_mux；lb=1：环回 FIFO。
//         比较拆三级：sk1 输入端每段只做 ≤ 24 位输入的等值比较（16 位 IP 段 / 12 位 VID 对寄存器，2 级 LUT）；
//         skh 输入端是每项的 gid_entry_hit（类别 4 位 + 5 个比较位 = 9 输入，2 级）与 MAC / 常量 5 段 + lb_on 的与（1 级）；
//         sk2 输入端是 17 项命中的或 + sop 选择（2 级）。
//         sk2 的 m_ready 只是 lb 位选 sk3.s_ready（寄存器）或 FIFO.s_ready（寄存器）。
//         线路方向的 RoCE 帧固定多 4 拍（≈ 10.2 ns；加 skh 之前是 3 拍），吞吐不变（skid 每拍一拍）。
//   合流：线路帧先进 ska，环回帧出 FIFO 后进 skb（输入端把末拍字节数展开成 keep），仲裁只看两个 skid 的
//         寄存器输出；选路 sel_q 是寄存器，在帧边界前一拍就定好下一帧走哪路，背靠背帧之间没有空拍。
//         输出直接接 rx_demux（它的输入本身有一级 skid，in_ready 只依赖寄存器）。线路方向多 1 拍。
//
// 仲裁与反压：
//   * 环回 FIFO 是**整帧 FIFO + 满则整帧丢弃**（axis_async_fifo FRAME_FIFO + DROP_WHEN_FULL，s_axis_tready 恒 1）。
//     这是故意的：同一 lane 的 roce_tx 既发请求也发 ACK / READ RESP，若环回能反压发送，就形成
//     TX → 环回 → RX demux → parse → 引擎 → TX 的依赖环（引擎等 TX 发响应、TX 等 RX 收下环回帧）。
//     丢帧与线路丢包同语义，靠 RC 的 go-back-N 恢复，计 LB_DROP。
//   * 小帧余量：单 QP 大消息时 TX 线速灌满 FIFO，若回给自己的 ACK / NAK 也在满 FIFO 前被丢，
//     恢复只能等重传超时（B0132 上板吞吐塌到 0.1 Gbps 以下）。所以 FIFO 占用 ≥ FIFO_DEPTH − SINGLE_RESERVE
//     （水位）时，**多拍帧在首拍就整帧丢**（不进 FIFO）；单拍帧（ACK / NAK / READ 请求 / CNP 等，首拍即末拍）
//     不看水位，只在 FIFO 真满时才丢。仍然「满则丢、不反压」，s_axis_tready / tx_in_ready 语义不变。
//     水位用 FIFO 写侧已寄存的占用（s_status_depth）再寄存一拍比较，判定随数据寄存进 sk2（同 lb 位的做法）。
//   * 深度 2048 拍（256 KB）：M20K 2K×10 模式单块深度的上限，不需要深度级联与读出多路选择；1032 位宽共 104 块。
//   * 合流按帧轮询：两路都有帧时一帧一换，只有一路时不让。线路帧不会被饿死；环回占 RX 带宽时
//     rx_front 的暂存照常吸收、照常按水位发 PFC（与线路拥塞同一套机制）。
//   * 准入：FIFO 占用 ≥ LB_XOFF 时置 lb_xoff，降到 ≤ LB_XON 才清（滞回），两级同步到 core 域交给各 lane 的
//     roce_req：目的是本机的 QP 停止派发新请求包（与 PFC pause 同一道闸），相当于对自己的环回缓冲做 PFC 式 XOFF / XON。
//     这不是反压：s_axis_tready 仍恒 1、满则丢的语义不变；ACK / NAK / READ RESP 不受挡（它们由 roce_resp 出，挡了就回到
//     上面的依赖环）。已派发的包（roce_tx 在途 FIFO 64 个任务 + 包间流水 16 包）照常到达，超出余量的仍按水位 / 真满丢，
//     由 RC 重传恢复。门限的取法：XOFF 尽量低，给 XOFF 之后到达的在途包留最多的余量（LB_HI − LB_XOFF）；
//     XON 要盖住「XON → roce_req 重新派发 → DMA 读 → 到达 FIFO」这段（约 2 µs）里 RX 排走的量，否则 FIFO 排空、RX 空转。
//
// 计数（mac 域事件，roce_gray_cnt 跨到 core 域，roce_debug 0x07D4 / 0x07D8 / 0x07DC 读）：
//   counter_lb_frames  分流进环回的帧数（含被丢的）；counter_lb_drop 环回丢帧总数（FIFO 真满 + 水位以上的多拍帧）；
//   counter_lb_rx 合流进 RX 的环回帧数。排空后 LB_FRAMES = LB_RX + LB_DROP。
`default_nettype none
`timescale 1ns/1ps
module roce_loopback import roce_pkg::*; #(
    parameter int DATA_W  = 1024,
    parameter int USERF_W = 7,          // 末拍有效字节数（0 = 128），同 roce_tx_mux
    parameter int FIFO_DEPTH = 2048,    // 环回整帧 FIFO 深度（拍）；MTU 4096 帧 33 拍、MTU 1024 帧 9 拍
    // 给单拍帧留的余量（拍）：要盖住水位判定的滞后（≈ 4 拍）+ 水位前刚放进的一个最大多拍帧（33 拍），
    // 剩下的才是单拍帧专用空间（≥ 90 拍）。
    parameter int SINGLE_RESERVE = 128,
    // 准入门限（拍）。XOFF 512 拍（64 KB）：之后到达的在途包（每 lane roce_tx 在途 FIFO 64 个任务 + 包间流水 16 包，
    // 1 KB 包 9 拍，约 720 拍）在 LB_HI − 512 = 1408 拍的余量内，单 lane（单 QP）不丢；XON 384 拍（48 KB）：放行后
    // 「派发 → DMA 读 → 到 FIFO」约 1～2 µs，其间 FIFO 按落地速率排走的量小于 384 拍，不会排空。LB_XOFF ≥ FIFO_DEPTH 即关掉准入
    // （lb_xoff 恒 0），台子做阴性对照用。
    parameter int LB_XOFF = 512,
    parameter int LB_XON  = 384
)(
    input  wire                 mac_clk,
    input  wire                 mac_rst,
    // 合流侧（u_ska / u_skb2 / sel_q / busy_q）的复位。必须与 mac_rst 同一级、逐拍相同（roce_top 从同一个源各寄存一份，
    // 见那里的 dp_mac_rst_lbr），下面有仿真断言逐拍核对。单独引一根的原因：合流侧贴着 u_rx_demux 的入口，
    // 分流侧与环回 FIFO 在另一片，一根复位寄存器要同时够到两边（sel_q 为了驱动宽数据选择又被综合复制成多份），
    // 被摆在中间，哪边都远；各一份后每份只管本片，源到两份是寄存器到寄存器的一段（可重定时）。
    input  wire                 mac_rst_rx,
    input  wire                 core_clk,
    // 配置（core 域、准静态，内部两级同步到 mac 域，与 roce_rx_front 的 config_sync 相同做法）
    input  wire                 config_enable,      // REG_CTRL.ENABLE
    input  wire                 config_lb_enable,   // ~REG_CTRL.LB_DIS（复位 1 = 环回开）
    input  wire  [31:0]         config_ip,          // REG_IPV4（GID 判据的下标 16 项，0 = 无效）
    input  wire  [47:0]         config_mac,
    // GID 表与 VID_STRICT（REG_GID_* / REG_VLAN_CTRL，core 域、准静态，同上一起两级同步）
    input  wire                     config_vid_strict,
    input  wire  [GID_NUM*32-1:0]   config_gid_ip,      // 第 k 项 [k*32 +: 32]，网络序字节 0 在 [7:0]（同 REG_IPV4）
    input  wire  [GID_NUM*12-1:0]   config_gid_vid,
    input  wire  [GID_NUM-1:0]      config_gid_vlan_en,
    input  wire  [GID_NUM-1:0]      config_gid_valid,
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
    // 准入（core 域，两级同步）：环回 FIFO 过 XOFF 水位，未回到 XON 以下
    output wire                 lb_xoff,
    // 计数（core 域）
    output wire  [31:0]         counter_lb_frames,
    output wire  [31:0]         counter_lb_drop,
    output wire  [31:0]         counter_lb_rx
);
    localparam int KEEP_W = DATA_W / 8;
    // USERF 的低 LB_W 位是末拍字节数，往上是发送边带（roce_pkg TX_SB_W，VLAN / 出口优先级）。
    // 发往 u_tx_mux 的帧原样带着边带（roce_vlan_tx 要用）；环回帧不插 tag，进环回 FIFO 时只留末拍字节数。
    localparam int LB_W   = $clog2(KEEP_W);
    localparam int TXW    = DATA_W + USERF_W + 1;          // {last, last_bytes, data}

    // ------------------------------------------------------------ 配置同步
    // 本模块自带一份（不复用 rx_front 已同步好的那份，两个模块在布局上可能离得远），约 818 位 × 2 级。
    localparam int NE      = GID_NE;                     // GID 表 16 项 + REG_IPV4（下标 16）
    localparam int O_VALID = 0;
    localparam int O_VEN   = O_VALID + GID_NUM;
    localparam int O_VID   = O_VEN   + GID_NUM;
    localparam int O_GIP   = O_VID   + GID_NUM*12;
    localparam int O_STR   = O_GIP   + GID_NUM*32;
    localparam int O_MAC   = O_STR   + 1;
    localparam int O_IP    = O_MAC   + 48;
    localparam int O_ON    = O_IP    + 32;
    localparam int CFG_W   = O_ON    + 1;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg [CFG_W-1:0] cfg_sync1;
    reg [CFG_W-1:0] cfg_sync2;
    always @(posedge mac_clk) begin
        cfg_sync1 <= {config_enable & config_lb_enable, config_ip, config_mac, config_vid_strict,
                      config_gid_ip, config_gid_vid, config_gid_vlan_en, config_gid_valid};
        cfg_sync2 <= cfg_sync1;
    end
    wire                  lb_on       = cfg_sync2[O_ON];
    wire [31:0]           local_ip    = cfg_sync2[O_IP  +: 32];
    wire [47:0]           local_mac   = cfg_sync2[O_MAC +: 48];
    wire                  vid_strict  = cfg_sync2[O_STR];
    wire [GID_NUM*32-1:0] gid_ip      = cfg_sync2[O_GIP +: GID_NUM*32];
    wire [GID_NUM*12-1:0] gid_vid     = cfg_sync2[O_VID +: GID_NUM*12];
    wire [GID_NUM-1:0]    gid_vlan_en = cfg_sync2[O_VEN +: GID_NUM];
    wire [GID_NUM-1:0]    gid_valid   = cfg_sync2[O_VALID +: GID_NUM];

    // 配置派生（准静态，只依赖 CSR）：每项类别 {u_ok, t_any, t_en, t_noen} 寄存一拍（同 roce_vlan_rx 的做法）。
    // 比较的 IP / VID 直接用 cfg_sync2（已是寄存器，拼接不加逻辑）。
    wire [NE*32-1:0] e_ip      = {local_ip, gid_ip};
    wire [NE*12-1:0] e_vid     = {12'd0, gid_vid};
    wire [NE-1:0]    e_valid   = gid_ne_valid(gid_valid, local_ip);
    wire [NE-1:0]    e_vlan_en = gid_ne_vlan_en(gid_vlan_en);
    reg  [NE*4-1:0]  e_cls;
    always @(posedge mac_clk)
        for (int k = 0; k < NE; k++)
            e_cls[k*4 +: 4] <= gid_entry_class(e_valid[k], e_vlan_en[k], vid_strict);

    // ------------------------------------------------------------ 分流第 1 级：比较 + sop
    // 输入来自 u_lane_tx_mux 的输出寄存片，比较只做 ≤ 16 位等值（每段 2 级 LUT），结果随数据寄存进 sk1。
    reg  in_frame;                                        // 输入侧：正处于帧中（已过首拍）
    wire in_fire = tx_in_valid && tx_in_ready;
    always @(posedge mac_clk) begin
        if (mac_rst)      in_frame <= 1'b0;
        else if (in_fire) in_frame <= !tx_in_last;
    end
    // 发送边带：USERF[LB_W +: 16] = {vlan_en, PCP, VID}，整帧每拍相同。USERF 里没有边带（老接法 / 台子）时按不带 tag。
    wire        in_tagged;
    wire [11:0] in_vid;
    if (USERF_W >= LB_W + 16) begin : g_sb
        assign in_tagged = tx_in_last_bytes[LB_W + 15];
        assign in_vid    = tx_in_last_bytes[LB_W +: 12];
    end else begin : g_nosb
        assign in_tagged = 1'b0;
        assign in_vid    = 12'd0;
    end
    // 每段 ≤ 24 位输入（16 位对寄存器 = 32 输入，12 位 VID 对寄存器 = 24 输入，或 24 位对常量），都是 2 级 6 输入 LUT。
    wire [4:0] cmp_fix;
    assign cmp_fix[0] = (tx_in_data[0 +: 16]      == local_mac[15:0]);
    assign cmp_fix[1] = (tx_in_data[16 +: 16]     == local_mac[31:16]);
    assign cmp_fix[2] = (tx_in_data[32 +: 16]     == local_mac[47:32]);
    // 其余固定字段（常量比较）：EtherType 0x0800 + IPv4 IHL=5；UDP + dport 4791
    assign cmp_fix[3] = (tx_in_data[12*8 +: 16]   == 16'h0008) && (tx_in_data[14*8 +: 8] == 8'h45);
    assign cmp_fix[4] = (tx_in_data[23*8 +: 8]    == 8'h11)    && (tx_in_data[36*8 +: 16] == 16'hB712);
    // GID 表每项：DIP 高低两段、VID（下标 16 = REG_IPV4，VID 恒 0）
    wire [NE-1:0] cmp_ip_lo, cmp_ip_hi, cmp_vid;
    for (genvar k = 0; k < NE; k++) begin : g_cmp
        assign cmp_ip_lo[k] = (tx_in_data[30*8 +: 16] == e_ip[k*32 +: 16]);
        assign cmp_ip_hi[k] = (tx_in_data[32*8 +: 16] == e_ip[k*32 + 16 +: 16]);
        assign cmp_vid[k]   = (in_vid == e_vid[k*12 +: 12]);
    end
    wire cmp_vid_zero = (in_vid == 12'd0);

    localparam int C1X = 1 + 5 + 2 + 3*NE;                // {sop, fix, tagged, vid_zero, vid_eq, ip_hi, ip_lo}
    wire             c1_valid, c1_ready;
    wire [TXW-1:0]   c1_beat;
    wire             c1_sop, c1_tagged, c1_vid_zero;
    wire [4:0]       c1_fix;
    wire [NE-1:0]    c1_ip_lo, c1_ip_hi, c1_vid_eq;
    roce_skid #(.WIDTH(TXW + C1X)) u_sk1 (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(tx_in_valid), .s_ready(tx_in_ready),
        .s_data({!in_frame, cmp_fix, in_tagged, cmp_vid_zero, cmp_vid, cmp_ip_hi, cmp_ip_lo,
                 tx_in_last, tx_in_last_bytes, tx_in_data}),
        .m_valid(c1_valid), .m_ready(c1_ready),
        .m_data({c1_sop, c1_fix, c1_tagged, c1_vid_zero, c1_vid_eq, c1_ip_hi, c1_ip_lo, c1_beat})
    );

    // ------------------------------------------------------------ 分流第 2 级：每项命中
    // gid_entry_hit 与 roce_vlan_rx 的 sop_hit 是同一个函数。非首拍的命中位无意义（下一级只在首拍取用）。
    wire [NE-1:0] c1_hit;
    for (genvar k = 0; k < NE; k++) begin : g_hit
        assign c1_hit[k] = gid_entry_hit(e_cls[k*4 +: 4], c1_ip_lo[k] && c1_ip_hi[k], c1_tagged, c1_vid_eq[k], c1_vid_zero);
    end
    wire c1_fix_ok = lb_on && (&c1_fix);

    // u_skh 的输出沿用加 skh 之前 u_sk1 输出的名字 s1_*：下面的整帧判定与小帧余量几行不动
    // （test/sim/roce_sys/lb_inject_hook.sh 按这几行原文打补丁）。
    wire             s1_valid, s1_ready, s1_sop, s1_fix_ok;
    wire [NE-1:0]    s1_hit;
    wire [TXW-1:0]   s1_beat;
    roce_skid #(.WIDTH(TXW + 2 + NE)) u_skh (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(c1_valid), .s_ready(c1_ready),
        .s_data({c1_sop, c1_fix_ok, c1_hit, c1_beat}),
        .m_valid(s1_valid), .m_ready(s1_ready),
        .m_data({s1_sop, s1_fix_ok, s1_hit, s1_beat})
    );

    // ------------------------------------------------------------ 分流第 3 级：整帧判定
    // 首拍：lb = 开关 && MAC / 常量段全中 && 17 项任一命中；后续拍沿用首拍的判定（lb_hold）。
    // 17 输入或 = 3 个 LUT，再与 fix_ok / sop / lb_hold 合成 1 个 6 输入 LUT，共 2 级。
    reg  lb_hold;
    wire s1_fire  = s1_valid && s1_ready;
    wire s1_local = s1_fix_ok && (|s1_hit);
    wire s1_lb    = s1_sop ? s1_local : lb_hold;
    always @(posedge mac_clk) begin
        if (mac_rst)                lb_hold <= 1'b0;
        else if (s1_fire && s1_sop) lb_hold <= s1_local;
    end

    // 小帧余量：首拍时 hd = 水位 && 不是末拍（多拍帧），后续拍沿用首拍的判定（hd_hold）。
    // hw_q 是寄存器（见下方环回 FIFO 处），这里与 lb 位同级：sop / hw_q / last / hd_hold 4 输入，1 级 LUT。
    // hd 对线路帧无意义（只在 lb = 1 时用）。
    reg  hw_q;
    reg  hd_hold;
    wire s1_last = s1_beat[TXW-1];
    wire s1_hd   = s1_sop ? (hw_q && !s1_last) : hd_hold;
    always @(posedge mac_clk) begin
        if (mac_rst)                hd_hold <= 1'b0;
        else if (s1_fire && s1_sop) hd_hold <= hw_q && !s1_last;
    end

    wire             s2_valid, s2_ready, s2_lb, s2_hd;
    wire [TXW-1:0]   s2_beat;
    roce_skid #(.WIDTH(TXW + 2)) u_sk2 (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(s1_valid), .s_ready(s1_ready),
        .s_data({s1_hd, s1_lb, s1_beat}),
        .m_valid(s2_valid), .m_ready(s2_ready),
        .m_data({s2_hd, s2_lb, s2_beat})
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
    // hd = 1 的帧（水位以上的多拍帧）照常握手（lbq_s_ready）但 tvalid 不给 FIFO，整帧丢在 FIFO 外面。
    localparam int LBQ_AW = $clog2(FIFO_DEPTH);
    localparam int LB_HI  = FIFO_DEPTH - SINGLE_RESERVE;
    wire              lbq_m_valid, lbq_m_ready, lbq_m_last, lbq_overflow;
    wire [LBQ_AW:0]   lbq_depth;
    wire [DATA_W-1:0] lbq_m_data;
    wire [LB_W-1:0]   lbq_m_last_bytes;
    axis_async_fifo #(
        .DEPTH(FIFO_DEPTH), .DATA_WIDTH(DATA_W), .KEEP_ENABLE(0), .LAST_ENABLE(1),
        .USER_ENABLE(1), .USER_WIDTH(LB_W),
        .FRAME_FIFO(1), .DROP_OVERSIZE_FRAME(1), .DROP_BAD_FRAME(0), .DROP_WHEN_FULL(1)
    ) u_lb_fifo (
        .s_clk(mac_clk), .s_rst(mac_rst),
        .s_axis_tdata(s2_beat[DATA_W-1:0]), .s_axis_tkeep('0),
        .s_axis_tvalid(s2_valid && s2_lb && !s2_hd), .s_axis_tready(lbq_s_ready),
        .s_axis_tlast(s2_beat[TXW-1]), .s_axis_tid(8'd0), .s_axis_tdest(8'd0),
        .s_axis_tuser(s2_beat[DATA_W +: LB_W]),
        .m_clk(mac_clk), .m_rst(mac_rst),
        .m_axis_tdata(lbq_m_data), .m_axis_tkeep(), .m_axis_tvalid(lbq_m_valid), .m_axis_tready(lbq_m_ready),
        .m_axis_tlast(lbq_m_last), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(lbq_m_last_bytes),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(lbq_depth), .s_status_depth_commit(), .s_status_overflow(lbq_overflow),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );

    // 水位：s_status_depth 是 FIFO 写侧的寄存器（wr_ptr_reg − 同步过来的读指针，含正在写的半帧，读指针滞后 3 拍，
    // 只会偏大），这里与常量比较后再寄存一拍。占用 ≥ LB_HI 时 hw_q = 1。
    // 判定滞后：wr_ptr → s_depth_reg 1 拍、→ hw_q 1 拍、首拍从 skh 输出（s1）到写进 FIFO 再 1～2 拍，合计 ≤ 4 拍
    // （skh 在 hd 判定之前，判定到写 FIFO 之间仍是 sk2 一级，滞后不变）；
    // 加上水位前刚放行的一个多拍帧（≤ 33 拍），多拍帧最多占到 LB_HI + 37，单拍帧至少还有 SINGLE_RESERVE − 37 拍。
    always @(posedge mac_clk) begin
        if (mac_rst) hw_q <= 1'b0;
        else         hw_q <= (lbq_depth >= (LBQ_AW+1)'(LB_HI));
    end

    // 准入水位（滞回）。两个比较先各自寄存（lbq_depth 是 FIFO 写侧寄存器，12 位与常量比较 2 级 LUT），
    // xoff_q 只是 3 个寄存器 + lb_on 的 1 级 LUT。lbq_depth 只会偏大（读指针同步滞后），XOFF 偏早、XON 偏晚，方向保守。
    reg xoff_ge_q, xon_gt_q, xoff_q;
    always @(posedge mac_clk) begin
        if (mac_rst) begin
            xoff_ge_q <= 1'b0;
            xon_gt_q  <= 1'b0;
            xoff_q    <= 1'b0;
        end else begin
            xoff_ge_q <= (LB_XOFF < FIFO_DEPTH) && (lbq_depth >= (LBQ_AW+1)'(LB_XOFF));
            xon_gt_q  <= (lbq_depth > (LBQ_AW+1)'(LB_XON));
            xoff_q    <= lb_on && (xoff_ge_q || (xoff_q && xon_gt_q));
        end
    end
    // 单比特电平跨到 core 域（mac / core 是异步时钟组，见 roce.sdc），两级同步；准入只是速率调节，晚几拍无妨。
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg [1:0] xoff_core_sync;
    always @(posedge core_clk) xoff_core_sync <= {xoff_core_sync[0], xoff_q};
    assign lb_xoff = xoff_core_sync[1];

    // synthesis translate_off
    initial begin
        if (LB_XON >= LB_XOFF)
            $fatal(1, "roce_loopback: LB_XON=%0d 必须小于 LB_XOFF=%0d", LB_XON, LB_XOFF);
        if (SINGLE_RESERVE < 48 || SINGLE_RESERVE >= FIFO_DEPTH)
            $fatal(1, "roce_loopback: SINGLE_RESERVE=%0d 不合理（要 ≥ 48 且小于 FIFO_DEPTH=%0d）", SINGLE_RESERVE, FIFO_DEPTH);
    end
    // synthesis translate_on

    // ------------------------------------------------------------ 合流输入级
    function automatic [KEEP_W-1:0] keep_from_length(input [LB_W-1:0] n);
        keep_from_length = (n == '0) ? {KEEP_W{1'b1}} : ((KEEP_W'(1) << n) - KEEP_W'(1));
    endfunction
    localparam int RXW = DATA_W + KEEP_W + 1;              // {last, keep, data}

    wire           a_valid, a_ready, b_valid, b_ready;
    wire [RXW-1:0] a_beat, b_beat;
    // B0143：u_ska / u_skb2（合流两路的末级）开 RING（端口逐拍不变，见 roce_skid.sv）。B0142 mac_clk：rx_demux 的 ready
    // （原来是 4 个 lane FIFO s_ready_reg 的组合 4 选 1）经 a_ready / b_ready 驱动这两级 1153 位 main_data 的装载使能，
    // u_ska −0.103（402 条，末跳 LUT X190 → main_data X177 0.674 ns）、u_skb2 −0.063 / 经 retimer 推进 rx_demux sop 译码的 −0.128。
    // RING 下 a_ready / b_ready 只进读指针与两个占用位；rx_demux 的 in_ready 也改成了寄存器（它的输入缓冲同样是 RING）。
    // 代价：a_beat / b_beat 到 rx_demux 多一级 2 选 1（读指针），与 sel_q 的合流选择相邻，rx_demux 侧只把它们存进缓冲项。
    roce_skid #(.WIDTH(RXW), .RING(1'b1)) u_ska (
        .clk(mac_clk), .rst(mac_rst_rx),
        .s_valid(rx_in_valid), .s_ready(rx_in_ready),
        .s_data({rx_in_last, rx_in_keep, rx_in_data}),
        .m_valid(a_valid), .m_ready(a_ready),
        .m_data(a_beat)
    );
    // 环回出口两级 skid（u_skb 贴 FIFO、u_skb2 贴合流 / rx_demux）。FIFO 加深到 2048 后 103 个 M20K
    // 铺在 4 列 × 29 行（B0133：X173～X196、Y68～Y96），读出到 rx_demux 入口约 80 格，B0133 一级 skid 被 retimer
    // 拉回 M20K 旁，剩 2 级 LUT + 长线到 u_rx_demux|skid_data，−0.005。多一级只让环回帧晚 1 拍，线路帧不受影响。
    wire           b0_valid, b0_ready;
    wire [RXW-1:0] b0_beat;
    roce_skid #(.WIDTH(RXW)) u_skb (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(lbq_m_valid), .s_ready(lbq_m_ready),
        .s_data({lbq_m_last, (lbq_m_last ? keep_from_length(lbq_m_last_bytes) : {KEEP_W{1'b1}}), lbq_m_data}),
        .m_valid(b0_valid), .m_ready(b0_ready),
        .m_data(b0_beat)
    );
    roce_skid #(.WIDTH(RXW), .RING(1'b1)) u_skb2 (
        .clk(mac_clk), .rst(mac_rst_rx),
        .s_valid(b0_valid), .s_ready(b0_ready),
        .s_data(b0_beat),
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
        if (mac_rst_rx) begin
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
    // 合流侧复位必须与 mac_rst 逐拍相同（第一次复位之后开始核对；上电到第一次复位之间两者可能都是 X）
    reg rst_rx_seen = 1'b0;
    always @(posedge mac_clk) begin
        if (mac_rst) rst_rx_seen <= 1'b1;
        if (rst_rx_seen && (mac_rst_rx !== mac_rst))
            $fatal(1, "roce_loopback: mac_rst_rx=%b 与 mac_rst=%b 不同拍（合流侧复位必须与 mac_rst 同一级）", mac_rst_rx, mac_rst);
    end
    // synthesis translate_on

    // ------------------------------------------------------------ 计数
    // mac 域计数器复位：本地寄存一份 mac_rst（同 roce_rx_front 的 mac_rst_stat 做法，避免长复位网直连计数器）。
    reg mac_rst_stat;
    always @(posedge mac_clk) mac_rst_stat <= mac_rst;
    // LB_DROP = FIFO 真满整帧丢（lbq_overflow，丢弃帧末拍的下一拍）+ 水位以上的多拍帧（hd 帧末拍握手）。
    // 两者不会同拍：真满丢弃的帧末拍在 t，overflow 在 t+1 拍；下一帧最早 t+1 拍开始，多拍帧末拍 ≥ t+2。
    reg ev_lb_frame, ev_lb_drop, ev_lb_rx;
    wire hd_drop_last = s2_valid && s2_lb && s2_hd && lbq_s_ready && s2_beat[TXW-1];
    always @(posedge mac_clk) begin
        ev_lb_frame <= s2_valid && s2_lb && lbq_s_ready && s2_beat[TXW-1];
        ev_lb_drop  <= lbq_overflow || hd_drop_last;
        ev_lb_rx    <= b_valid && b_ready && b_beat[RXW-1];
    end
    // synthesis translate_off
    always @(posedge mac_clk)
        if (!mac_rst && lbq_overflow && hd_drop_last)
            $fatal(1, "roce_loopback: 真满丢弃与水位丢弃同拍，LB_DROP 会少计");
    // synthesis translate_on
    roce_gray_cnt u_cnt_lb_frames (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_frame),
                                   .dest_clk(core_clk), .dest_count(counter_lb_frames));
    roce_gray_cnt u_cnt_lb_drop   (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_drop),
                                   .dest_clk(core_clk), .dest_count(counter_lb_drop));
    roce_gray_cnt u_cnt_lb_rx     (.source_clk(mac_clk), .source_rst(mac_rst_stat), .source_increment(ev_lb_rx),
                                   .dest_clk(core_clk), .dest_count(counter_lb_rx));
endmodule
`default_nettype wire
