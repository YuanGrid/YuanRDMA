// roce_rx_demux.sv
// 方案 A（B6407）：两路 MAC 合并后的 frame 流按 dest_qpn 分流到 LANES 条独立通路，
// 每条通路各自过自己的 CDC，进入 core_clk 域后接自己的 roce_rx_parse。
//
// 为什么要拆（两个独立的问题，一次解决）：
//
// 1) **head-of-line blocking**。原来 rx_frame → 单份 roce_rx_parse → roce_rx_qpn_split。
//    rx_qpn_split 的准入是 `!payload_busy && lane_header_ready[dest]`，而 lane 的
//    header_ready 来自 roce_rx_disp 的 !busy，后者要等 roce_resp 走到 WRITE_BACK 才清
//    （实测 16.000 拍/包）。一个包进了忙 lane，整条共享流就被堵住，后面发给空闲 lane
//    的包全部排队。B6405/B6406 实测 `-q 4` server write 48.36 Gb/s ≈ `-q 1` 的 50.29，
//    而 server read `-q 4` 能到 281.77（它不经过这条链）。
//
// 2) **单条 CDC 的带宽天花板**。1024 bit @ core_clk 100 MHz = 102.4 Gb/s，扣掉帧开销
//    （1 KB 帧占 9 拍，payload 8 拍）后 payload 上限约 91 Gb/s。`-q 4` 的 client read
//    需要 4 × 29.13 = 116 Gb/s，**不改 CDC 结构永远到不了**。分流放在 CDC 之前、
//    mac_clk 域（390.63 MHz，1024 bit → 约 400 Gb/s，= eth_mac_clk/o_clk_pll，STA 实测 2.560 ns），
//    每 lane 一份 64 拍异步 FIFO，
//    上界就从 102.4 抬到 4 × 102.4 = 409 Gb/s。
//
// 为什么分流能放在首拍：dest_qpn 在 BTH 字节 47..49，落在首拍（1024 bit = 128 B）之内，
// 与 roce_rx_parse 读它的位置完全一致（roce_rx_parse.sv:106）。不需要缓冲整帧。
//
// 归属规则与 roce_rx_qpn_split 一致：qp_valid=0（QPN 不在本端范围）的包交给 lane 0，
// 由它的 resp 计 RX_BAD_QP，计数口径不变。
//
// 本模块工作在 mac_clk 域（输入）与 core_clk 域（输出）之间，FIFO 自带跨域；
// 复位在两侧各自同步，与 roce_rx_front 里原有 u_cdc 的处理方式一致。
//
// ---- OUT_DW：core 侧输出位宽 1024 或 2048 ---------------------------------------------
// mac 侧输入恒为 1024 位。core_clk 下 1024 位一条 lane 只有 256 Gb/s，是单 QP 收方向的上限；
// OUT_DW=2048 时每 lane 的异步 FIFO 一个条目装两个 mac 拍（512 Gb/s/lane）：
//   - 帧的第 2k 拍（帧内从 0 数）先存进半拍寄存器 lo，第 2k+1 拍到来时与它拼成
//     {第 2k+1 拍, 第 2k 拍} 一起写 FIFO —— 帧第 0 字节仍在条目 bit[7:0]；
//   - 帧在偶数序号的拍上结束（共奇数个 mac 拍）时，末拍单独成一个条目，高半 keep 为 0
//     （高半数据是该拍的副本，无意义，下游只认 keep / last）；
//   - lo 只存「非末拍」，所以帧结束时 lo 必空，帧与帧之间不会拼错。
// FIFO 写速率因此减半（每两个 mac 拍一次），core 侧每拍读一个 2048 位条目。
// FIFO 深度 DEPTH 按条目数算：两种位宽都是 64 条目（2048 位时等于 128 个 mac 拍），
// M20K 用量只由位宽决定（512 深模式下 64 与 32 深占同样多块），所以不缩深度。
// OUT_DW=1024 时走原来的直写路径。
//
// ---- B0143 时序：输入缓冲 + 每 lane 写入级 ----------------------------------------------------
// mac 域结构：入口 2 项环形缓冲（roce_skid RING，in_ready 是寄存器）→ [OUT_DW=2048：半拍寄存器 lo 拼条目]
//   → 每 lane 一级写入寄存器（贴本 lane FIFO）→ 每 lane 异步 FIFO。
// 原来入口是 1 项 skid、in_ready 组合地看 4 个 FIFO 的 s_ready_reg，skid 数据直接广播到 4 个 lane 的 M20K；
// B0142 mac_clk 这一带四组违例（−0.128 / −0.114 / −0.103 / −0.046）的起因与改法见下面两段注释。
// 代价：入口 → FIFO 写入多 1 个 mac 拍；每 lane 多 OUT_DW + OUT_DW/8 + 2 个触发器。吞吐不变（含同一 lane 背靠背单拍帧）。
`default_nettype none
`timescale 1ns/1ps
module roce_rx_demux
    import roce_pkg::*;
#(
    parameter int LANES  = 4,
    parameter int DEPTH  = 64,              // 每 lane 的异步 FIFO 深度（OUT_DW 位条目数）
    parameter int OUT_DW = 1024             // core 侧输出位宽：1024 或 2048
)(
    // 输入：mac_clk 域（roce_rx_front 两路合并后的 frame 流）
    input  wire                mac_clk,
    input  wire                mac_rst,
    // 每 lane 写入侧（写入级 st_valid、FIFO 写口 s_rst、三个统计计数）的复位。必须与 mac_rst 同一级、逐拍相同
    // （roce_top 从同一个源各寄存一份，见那里的 dp_mac_rst_dmx_lane）；下面有仿真断言逐拍核对。
    // 为什么单独引一组：原来一根复位寄存器 dp_mac_rst_demux 要同时够到入口缓冲与 4 个 lane 的 FIFO（各贴各的 M20K），
    //   到各 lane u_fifo 写指针的同步清零虽是 0 级逻辑，但复位寄存器被摆在中间、哪个 lane 都远，走线与时钟偏斜
    //   使它成为 mac_clk 上余量最小的路径之一。每 lane 一份后，复位源到各 lane 复制品是寄存器到寄存器的一段（扇出 1、可重定时），
    //   复制品到本 lane FIFO 是本地短线。
    input  wire [LANES-1:0]    mac_rst_lane,
    input  wire                in_valid,
    output wire                in_ready,
    input  wire  [1023:0]      in_data,
    input  wire  [127:0]       in_keep,
    input  wire                in_last,
    // 输出：core_clk 域，每 lane 一条 frame 流
    input  wire                clk,
    input  wire                rst,
    output wire [LANES-1:0]    lane_valid,
    input  wire [LANES-1:0]    lane_ready,
    output wire [LANES*OUT_DW-1:0]     lane_data,
    output wire [LANES*OUT_DW/8-1:0]   lane_keep,
    output wire [LANES-1:0]    lane_last,
    // 调试（mac_clk 域）：{in_frame, 3'd0, sel}，打平成 4 位以对接 roce_debug 的
    // core_rx_split_state 端口（原来放 {payload_busy, payload_owner}，语义已由本模块取代）
    output wire [3:0]          debug_state,
    // 每 lane 统计（core_clk 域，格雷码跨过来）。B6408 加。
    //   为什么需要：B6407 上板时 RX_DROP 一度被当作「每 lane FIFO 溢出」的证据，
    //   实际它来自 roce_rx_front 的 staging FIFO。demux 自己的丢弃/阻塞
    //   完全没有观测口，只能从 RX_DUP / RX_SEQ_ERR / RETX_NAK 间接推断，归因成本很高。
    //   这里按 lane 分开计数，才能直接回答「是哪个 lane 被堵」。
    output wire [LANES*32-1:0] lane_frames,     // 该 lane 收进的帧数（SOP 拍计数）
    output wire [LANES*32-1:0] lane_stall,      // 该 lane FIFO 满、skid 里的拍推不进去的拍数
    output wire [LANES*32-1:0] lane_sop_stall   // 其中「卡在帧首拍」的次数：这是真正的丢包风险
);
    localparam int LANE_W = (LANES <= 2) ? 1 : (LANES <= 4) ? 2 : 3;

    // SOP 同拍解析：dest_qpn 在 BTH 字节 47..49（与 roce_rx_parse 同一位置）
    wire [23:0] sop_qpn = {in_data[47*8 +: 8], in_data[48*8 +: 8], in_data[49*8 +: 8]};
    wire        sop_qp_valid = (sop_qpn >= 24'(QPN_BASE)) && (sop_qpn < 24'(QPN_BASE + QP_NUM));
    // 必须按 LANES 取模，不能只取 LANE_W 位：LANES=1 时 LANE_W=1，而 QPN 低位仍会给出 1，
    // fifo_ready[1] 越界恒 0 → in_ready 永不有效 → 整条流死锁（单 lane 仿真台子上就是这样）。
    // LANES 为 2 的幂时 `& (LANES-1)` 与取模等价，且综合成与门。
    wire [LANE_W-1:0] sop_lane_raw = sop_qp_valid ? sop_qpn[LANE_W-1:0] : '0;
    wire [LANE_W-1:0] sop_lane     = sop_lane_raw & LANE_W'(LANES - 1);

    // 整帧跟随 SOP 那拍锁定的 sel；帧中途不再改变
    reg               in_frame;
    reg  [LANE_W-1:0] sel;
    wire [LANE_W-1:0] cur_lane = in_frame ? sel : sop_lane;

    // ---------------------------------------------------------------- 输入缓冲（B0143：2 项环形缓冲）
    // B6407 起这里是 1 项 skid：in_ready = !skid_valid || skid_to_lo || fifo_ready[skid_lane]，组合地依赖 4 个 lane FIFO 的
    // s_ready_reg（各自贴在本 lane 的 M20K 旁）。B0142 mac_clk 三组违例都出在这条 ready 上：
    //   - s_ready_reg（X239）→ 4 选 1 → in_ready（X222）→ u_loopback|u_ska 装载使能（X190）→ 1153 位 main_data（X177），−0.103，402 条；
    //   - 同源 → u_skb2 使能 → main_data → 被 retimer 推进 sop 译码的 skid_lane 寄存器，−0.128；→ u_skb2 main_data −0.063；
    //   - in_ready → take_in → 本级 1153 位 skid_data 的装载使能。
    // 现在输入先进 roce_skid RING（端口与 2 项 FIFO 逐拍相同，见 roce_skid.sv）：in_ready 是寄存器 sr，上游（u_loopback 合流，
    // u_ska / u_skb2 也开了 RING）的 ready 只驱动读指针与占用位；本级数据项的装载使能只看本项占用位。
    // 帧首判断与 lane 译码仍在收进那拍做（与原来 skid_lane <= cur_lane 同一个式子），随数据存进缓冲项。
    // 延迟：上游 → 缓冲 1 拍（同原 skid），缓冲 → 写入级 1 拍（新增，见下），所以 demux 入口 → FIFO 写入多 1 拍；吞吐仍 1 拍/拍。
    localparam int IW = 1024 + 128 + 1 + LANE_W + 1;     // {sop, lane, last, keep, data}
    wire              h_valid, h_ready;
    wire [IW-1:0]     h_flat;
    roce_skid #(.WIDTH(IW), .RING(1'b1)) u_in (
        .clk(mac_clk), .rst(mac_rst),
        .s_valid(in_valid), .s_ready(in_ready),
        .s_data({!in_frame, cur_lane, in_last, in_keep, in_data}),
        .m_valid(h_valid), .m_ready(h_ready), .m_data(h_flat)
    );
    wire              take_in = in_valid && in_ready;
    wire [1023:0]     h_data  = h_flat[0 +: 1024];
    wire [127:0]      h_keep  = h_flat[1024 +: 128];
    wire              h_last  = h_flat[1152];
    wire [LANE_W-1:0] h_lane  = h_flat[1153 +: LANE_W];
    wire              h_sop   = h_flat[1153 + LANE_W];

    // 队头那拍本拍能否排出。OUT_DW=1024：只有经写入级进该 lane FIFO 一条路（h_to_lo 恒 0）。
    // OUT_DW=2048：帧内偶数序号的非末拍进半拍寄存器 lo（不占 FIFO，恒可排出），其余拍连同 lo 一起写。
    // h_ready 只依赖本模块寄存器（缓冲队头、lo_valid、各 lane 写入级的 st_valid）与 FIFO 的 s_ready_reg，扇出只到缓冲的读指针 / 占用位。
    wire                h_to_lo;
    wire [LANES-1:0]    st_ready;          // 各 lane 写入级本拍能收（空，或本拍正被 FIFO 取走）
    wire                h_dispatch  = h_valid && !h_to_lo;               // 队头要写 FIFO（经写入级）
    wire                h_fire_fifo = h_dispatch && st_ready[h_lane];    // 本拍真写进写入级
    assign h_ready = h_to_lo || st_ready[h_lane];
    wire [LANES-1:0]    st_load = h_fire_fifo ? (LANES'(1) << h_lane) : '0;
    // FIFO 写口（所有 lane 共用一组数据线，各 lane 写入级各自寄存一份）
    wire [OUT_DW-1:0]   fifo_wdata;
    wire [OUT_DW/8-1:0] fifo_wkeep;
    wire                entry_sop;      // 本拍要写的条目是否含帧首拍（统计 sop_stall 用）

    // ---------------------------------------------------------------- 每 lane 统计
    // 三个量都在 mac_clk 域产生，每拍每个 lane 最多 +1，用 roce_gray_cnt 跨到 core_clk。
    //
    //   lane_frames    ：该 lane 收进的帧数。计数点在「首拍被收进输入缓冲」，
    //                    与 in_frame 的建立同拍，一帧只加一次。
    //   lane_stall     ：队头有拍要写该 lane、但该 lane 写入级满且 FIFO 本拍不收，本拍推不进去。
    //                    这是 FIFO 深度的直接观测量——q1 压满一条 lane 时它会持续涨。
    //   lane_sop_stall ：其中「卡住的是帧首拍」的次数。首拍进不去意味着整个包要等，
    //                    持续出现就是真实的丢包/降速风险；帧中间偶尔 stall 一拍无碍。
    //
    // 名字叫 stall 而不是 overflow：axis_async_fifo 的 s_status_overflow 只在
    // FRAME_FIFO=1 时才有意义（按帧整包丢），本模块是 FRAME_FIFO=0，上层靠 in_ready
    // 反压，FIFO 本身不会溢出。真实的「丢」发生在更上游的 staging FIFO，所以这里
    // 观测的是**反压强度**，不是丢弃数。判读时看 lane_stall 的增长斜率即可。
    // OUT_DW=2048 时进 lo 的拍不写 FIFO，不算 stall（它本拍确实被收下了）。
    // B0143：写入级满一拍才算 stall，FIFO 满时比原来晚 1 拍开始计、同样晚 1 拍停（多一级缓冲），斜率不变。
    wire             stall_this    = h_dispatch && !st_ready[h_lane];
    wire [LANES-1:0] stall_lane    = stall_this ? (LANES'(1) << h_lane) : '0;

    // 卡住的是帧首拍才是真风险：整包要等，持续出现就降速/丢包。
    // OUT_DW=2048 时帧首拍可能已在 lo 里等着与第 1 拍拼条目，看的是「条目」是否含帧首拍。
    wire             sop_stall_this = stall_this && entry_sop;
    wire [LANES-1:0] sop_stall_lane = sop_stall_this ? (LANES'(1) << h_lane) : '0;

    // 帧数在「首拍被收下」那一拍计，与 in_frame 建立同拍，一帧一次。
    wire [LANES-1:0] frame_lane     = (take_in && !in_frame) ? (LANES'(1) << sop_lane) : '0;

    // 帧边界跟踪以「收进输入缓冲」为准
    always @(posedge mac_clk) begin
        if (mac_rst) begin
            in_frame <= 1'b0;
            sel      <= '0;
        end else if (take_in) begin
            if (!in_frame) begin
                sel      <= sop_lane;
                in_frame <= !in_last;
            end else if (in_last) begin
                in_frame <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------- 写 FIFO 的条目
    initial begin
        if (OUT_DW != 1024 && OUT_DW != 2048)
            $fatal(1, "roce_rx_demux: OUT_DW=%0d，只支持 1024 或 2048", OUT_DW);
    end

    generate
        if (OUT_DW == 2048) begin : gen_pack
            // 半拍寄存器 lo：存帧内偶数序号的非末拍，等下一拍（同帧、同 lane）来拼成一个条目。
            // lo 只在「拼好的条目写进写入级」那拍清空；它只存非末拍，所以帧尾时必空。
            // B0143：lo 的数据位只要 lo 空就每拍跟着队头走（使能只看 lo_valid 寄存器，同 roce_skid 的 skid_data 做法）；
            // lo_valid 置位那一拍 lo 必空、采到的正是那拍的队头，之后保持到清空。
            reg           lo_valid;
            reg  [1023:0] lo_data;
            reg  [127:0]  lo_keep;
            reg           lo_sop;
            assign h_to_lo = !lo_valid && !h_last;
            always @(posedge mac_clk) begin
                if (mac_rst)                    lo_valid <= 1'b0;
                else if (h_valid && h_to_lo)    lo_valid <= 1'b1;
                else if (h_fire_fifo)           lo_valid <= 1'b0;
            end
            always @(posedge mac_clk) begin
                if (!lo_valid) begin
                    lo_data <= h_data;
                    lo_keep <= h_keep;
                    lo_sop  <= h_sop;
                end
            end
            // 字节序：条目低 128 B 是先到的那拍。帧在偶数序号拍结束时 lo 为空，
            // 队头那拍放低半、高半 keep 为 0（高半数据复用 h_data，省一组选择器）。
            assign fifo_wdata = {h_data, lo_valid ? lo_data : h_data};
            assign fifo_wkeep = lo_valid ? {h_keep, lo_keep} : {128'd0, h_keep};
            assign entry_sop  = lo_valid ? lo_sop : h_sop;
        end else begin : gen_direct
            // 1024：一个 mac 拍一个条目
            assign h_to_lo    = 1'b0;
            assign fifo_wdata = h_data;
            assign fifo_wkeep = h_keep;
            assign entry_sop  = h_sop;
        end
    endgenerate

    // synthesis translate_off
    reg lane_rst_seen = 1'b0;
    always @(posedge mac_clk) begin
        if (mac_rst) lane_rst_seen <= 1'b1;
        if (lane_rst_seen && (mac_rst_lane !== {LANES{mac_rst}}))
            $fatal(1, "roce_rx_demux: mac_rst_lane=%b 与 mac_rst=%0d 不同拍（每 lane 复位必须与 mac_rst 同一级）", mac_rst_lane, mac_rst);
    end
    // synthesis translate_on

    genvar lane;
    generate
        for (lane = 0; lane < LANES; lane = lane + 1) begin : gen_lane
            wire                lane_rst = mac_rst_lane[lane];
            // ---- 写入级（B0143）：每 lane 一份 {data, keep, last} 寄存器，贴着本 lane 的 FIFO。
            // B0142 mac_clk：u_rx_demux|skid_data → gen_lane[3].u_fifo 的 M20K 输入寄存器 −0.114（lv1，skid_data X191 →
            // fifo_wdata 的 lo 选择 X218 → M20K X219,Y157，两段走线 1.309 + 0.821 ns），skid_last → u_fifo −0.046（240 条）：
            // 一份 skid 数据广播到 4 个 lane、各 58 个 M20K。现在广播只到 4 份写入级寄存器（寄存器到寄存器的长线，可重定时），
            // 写入级到本 lane M20K 是本地短线。
            // st_ready = 空、或本拍 FIFO 正取走当前这拍：1 拍/拍满吞吐。数据装载使能 = st_ready，只看本 lane 的两个寄存器
            // （st_valid 与 FIFO 的 s_ready_reg），与队头 / 其它 lane 无关；装进去的不是本 lane 的拍时 st_valid = 0，没人读。
            wire                fifo_ready;
            reg                 st_valid;
            reg  [OUT_DW-1:0]   st_data;
            reg  [OUT_DW/8-1:0] st_keep;
            reg                 st_last;
            // st_data 等写入级寄存器的装载使能是本 lane 的
            // st_ready，约 2300 位（OUT_DW=2048 时 st_data + st_keep + st_last）。一处 LUT 驱动
            // 这么多端点时 fitter 只能把它摆在中间（st_ready 一处扇出近千），
            // 于是 u_fifo|s_ready_reg → st_ready → st_data 使能
            // 三段走线加起来接近 mac_clk 整个周期。
            // maxfanout 让综合按 128 的扇出上限把这级 OR 复制若干份，每份贴着自己那一批端点摆放；
            // 逻辑不变（只是同一表达式的复制），端口行为逐拍相同。h_ready / 计数那一路改用原来
            // 共享的 st_ready（扇出小得多，且那条路不是本组违例）。
            // 但 maxfanout 属性对 Fitter 没有约束力。
            // 根因：st_ready_l 是一处 LUT（扇出约 2300），Fitter 摆在中间，三段走线都很长。
            // 修：把「控制路径」（st_valid 次态）与「数据路径」（st_data/keep/last 装载使能）
            // 显式切成两份独立 wire，各自只驱动自己那批端点，Fitter 可以独立复制/摆放。
            // 逻辑等价：两份表达式值恒同，只是被综合成独立网络，不共享同一个 LUT 节点。
            wire st_ready_ctrl = !st_valid || fifo_ready;   // 控制路径：扇出仅到 st_valid、st_load、h_ready
            (* keep *) wire st_ready_data = !st_valid || fifo_ready;   // 数据路径：扇出仅到 st_data/keep/last
            assign st_ready[lane] = st_ready_ctrl;
            always @(posedge mac_clk) begin
                if (lane_rst)              st_valid <= 1'b0;
                else if (st_ready_ctrl)    st_valid <= st_load[lane];
            end
            always @(posedge mac_clk) begin
                if (st_ready_data) begin
                    st_data <= fifo_wdata;
                    st_keep <= fifo_wkeep;
                    st_last <= h_last;
                end
            end

            // 每 lane 一份跨域 FIFO：s 侧 mac_clk、m 侧 core_clk。
            // FRAME_FIFO=0：本模块保证一帧只会进同一个 lane，不会跨 lane 打断。
            // 实例路径 gen_lane[n].u_fifo 被 roce.sdc 的 CDC 偏斜约束按名字引用，不能改名。
            // S_READY_REG=1：fifo_ready 是寄存器输出（满 → 不满晚 1 拍，读指针用晚一拍的同步值，只会更保守）。
            // B0143 起它只进本 lane 写入级的 st_ready（再到输入缓冲的读指针），不再经 in_ready 出模块。
            axis_async_fifo #(
                .DEPTH(DEPTH*OUT_DW/8), .DATA_WIDTH(OUT_DW), .KEEP_ENABLE(1), .KEEP_WIDTH(OUT_DW/8),
                .LAST_ENABLE(1), .USER_ENABLE(0), .S_READY_REG(1)
            ) u_fifo (
                .s_clk(mac_clk), .s_rst(lane_rst),
                .s_axis_tdata(st_data), .s_axis_tkeep(st_keep),
                .s_axis_tvalid(st_valid), .s_axis_tready(fifo_ready),
                .s_axis_tlast(st_last), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
                .m_clk(clk), .m_rst(rst),
                .m_axis_tdata(lane_data[lane*OUT_DW +: OUT_DW]), .m_axis_tkeep(lane_keep[lane*OUT_DW/8 +: OUT_DW/8]),
                .m_axis_tvalid(lane_valid[lane]), .m_axis_tready(lane_ready[lane]),
                .m_axis_tlast(lane_last[lane]), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
                .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
                .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
                .s_status_bad_frame(), .s_status_good_frame(),
                .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
                .m_status_bad_frame(), .m_status_good_frame()
            );

            // 每 lane 三个统计量，格雷码跨到 core_clk。W=32，饱和靠回绕（判读一律用增量）。
            roce_gray_cnt #(.W(32)) u_cnt_frames (
                .source_clk(mac_clk), .source_rst(lane_rst),
                .source_increment(frame_lane[lane]),
                .dest_clk(clk), .dest_count(lane_frames[lane*32 +: 32])
            );
            roce_gray_cnt #(.W(32)) u_cnt_stall (
                .source_clk(mac_clk), .source_rst(lane_rst),
                .source_increment(stall_lane[lane]),
                .dest_clk(clk), .dest_count(lane_stall[lane*32 +: 32])
            );
            roce_gray_cnt #(.W(32)) u_cnt_sop_stall (
                .source_clk(mac_clk), .source_rst(lane_rst),
                .source_increment(sop_stall_lane[lane]),
                .dest_clk(clk), .dest_count(lane_sop_stall[lane*32 +: 32])
            );
        end
    endgenerate

    // {in_frame, 保留位, sel}：LANES=4 时是 {in_frame, 1'b0, sel[1:0]}，正好 4 位
    assign debug_state = {in_frame, 1'b0, sel};
endmodule
`default_nettype wire
